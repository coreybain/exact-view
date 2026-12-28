# How InstantView works, and what we do differently

Findings from InstantView 3.24 R0004, the 2.24.1.0 dongle firmware it carries, and
read-only measurements on the M1 MacBook on 28 December 2026. Each claim says how
we know it. What our own code has proven on the dongle is listed near the end.

This file records interface facts only. Don't commit vendor binaries, firmware or
decompiled code to this repo.

## The setup

| Part | Value | Source |
| --- | --- | --- |
| Mac | MacBookPro17,1, M1, macOS 27.0 (26A428) | `sw_vers` |
| Dongle chip | Silicon Motion SM768, USB `090c:0768` | IORegistry |
| Link | 5 Gb/s, behind one VIA hub that also carries Ethernet and a card reader | IORegistry |
| Monitor on the dongle | BenQ GC2870, 1920x1080 at 60 Hz, HDMI | vendor log |
| Main monitor | LG HDR WFHD, 2560x1080 at 75 Hz | system_profiler |
| InstantView CPU | 19% in use, 3% when still | `ps`, `top` |
| WindowServer CPU | 56%, all displays and apps included | `ps` |

## What the vendor app does

1. Creates a virtual display with Apple's private `CGVirtualDisplay` class.
2. Captures it with ScreenCaptureKit.
3. Converts each changed area to YUV 4:2:0 and compresses it to JPEG on the CPU,
   using libjpeg-turbo 2.1.0. Full frames go as two 1920x544 halves.
4. Sends the JPEG over USB. The dongle decodes it onto its video overlay plane.

## Why text looks soft

4:2:0 keeps one colour sample for every 2x2 block of pixels. Coloured text, thin
lines and subpixel edges smear. JPEG quality is 90 to 99 depending on motion, so
compression adds a little more noise. Quality settings can't fix the 4:2:0 loss.

The app calls TurboJPEG with subsampling value 2, which is 4:2:0. Our reading of
the binary and a separate check by GPT 6.3 Astra agree.

## The path the vendor app never uses

The firmware has two planes per screen: an RGB graphics plane and a YUV overlay.
The Mac app only draws on the overlay, and turns it on with `0x40`.

The firmware also accepts packets with kind `4`. Format `0` in that packet means
uncompressed pixels. The firmware works out the depth as `size / (width * height) * 8`
and copies the pixels to the graphics plane with its DMA engine. That would be exact,
with no JPEG and no colour loss.

**Status: proven on the dongle.** Photos of the test chart show single red and blue pixel
columns, the border on all four edges and every colour in the right place.

Bandwidth is the limit. A full 1080p frame is 8.3 MB, so 60 full frames a second needs
498 MB/s and this link carries about 300. Typing, scrolling part of a window and
moving the pointer change far less than a full frame. Large movement doesn't fit, so it goes
to the video plane instead. See "Why dragging a window looks rough".

Another option would be 4:4:4 JPEG. The host's header parser knows that format,
but the firmware's overlay buffers are laid out for 4:2:0, so it is the weaker bet.

Apple's hardware JPEG encoder only produces 4:2:0, so it can't help with text.

## Packets

Little-endian. Every packet starts with the same prefix.

| Offset | Size | Field |
| --- | --- | --- |
| 0x00 | 12 | `smifalconsta` |
| 0x0c | 4 | Length of the whole packet |
| 0x10 | 4 | Type word: bits 0-2 kind, bit 28 view, bits 29-31 plane |
| 0x14 | 1 | Command, for control packets |

Kinds: 2 JPEG, 4 raw or SMI codec, 5 cursor, 6 control.
Planes: 5 overlay, 4 graphics. Plane 4 also turns the graphics plane on and the overlay
off when the copy ends. Plane 1 copies the same pixels but leaves both planes as they were.
The firmware accepts packets up to 14,745,600 bytes, so a full 1080p frame fits in one.

### Raw frame (kind 4)

| Offset | Size | Field |
| --- | --- | --- |
| 0x15 | 1 | 1 |
| 0x16 | 4 | Frame index |
| 0x1a | 4 | Payload size, counted from 0x30 |
| 0x1e | 1 | Part count in the high four bits, part number in the low four |
| 0x30 | 4 | Format, 0 for uncompressed |
| 0x34 | 16 | y, x, height, width, in that order |
| 0x44 | 4 | Pixel byte count |
| 0x50 | | Pixels, BGRA, no row padding |

Pixels must start on a 16-byte boundary or the copy engine ignores them.

### Commands we use

| Command | Meaning |
| --- | --- |
| 0x30 | Set mode, ten bytes per view |
| 0x31 | Monitor power. 0 is on |
| 0x32 | Host power. Frames are dropped until this is 1 |
| 0x40, 0x41 | Overlay on, off |
| 0x45 | Reset the frame index. No reply |
| 0xd7 | Heartbeats: mask, then on or off for each of the two timers. If one is on, the firmware resets itself after three misses. InstantView turns both on |
| 0x60, 0x61, 0x64 | EDID, version, mode list |
| 0x65 | Capabilities. Send it at startup, or the firmware may draw its logo over us |

`0x3e` and `0x3f` look like graphics on and off, but this firmware only acknowledges them.

Commands 0x06 to 0x0b write flash, registers or the bootloader. Our code doesn't
define them, and a test checks that.

### Replies, on the interrupt endpoint

| Kind | Meaning |
| --- | --- |
| Same as the command | Result, with the status at 0x11 |
| 0xe1 | Monitor plugged or unplugged, output mask at 0x11 |
| 0xe9 | Finished with a frame, drawn or discarded. Source at 0x11 (3 is raw), index at 0x14 |
| 0xec | Heartbeat |

## Measured on the dongle, 28 December 2026

- Opening it takes three steps: open interface 4, select alternate setting 1, then
  clear both pipes. Without the last step every transfer fails with `0xe00002ed`.
- It answers our power, heartbeat, capabilities, EDID, mode list and set-mode commands.
- Raw frames appear with the right colours and position.
- USB carries about 300 MB/s through the hub. That is the limit: 36 full 1080p
  frames a second. The dongle's own copy runs at about 530 MB/s.
- Full speed needs 4 MB in flight, in pieces of 1 or 2 MB. A whole frame in one packet
  is slower (23 frames a second), because the copy can't start until it has all arrived.
- A 64x16 change is drawn in about 1.3 ms.
- After the app is killed, the dongle resets and leaves the bus in 2.7 seconds.
- After our tool exits, InstantView reopens and takes the dongle back without a replug.

## Capture

The app captures the virtual display with CGDisplayStream, not ScreenCaptureKit.
ScreenCaptureKit leaves out windows marked `NSWindow.sharingType = .none`. Screenshot
tools mark their crosshairs that way, so they were missing from the monitor. Tested on
macOS 27.0 (26A428): ScreenCaptureKit hides such a window, CGDisplayStream shows it.

Apple's SDK marks CGDisplayStream obsolete from macOS 15, so the app looks it up at run
time and falls back to ScreenCaptureKit. The log says which one is in use.

The live test in `LiveCaptureTests.swift` covers this and exact colours. It needs an
unlocked Mac with Screen Recording permission. It passed on a second Mac on 28 December 2026.

## Sizes, HiDPI and mirroring

Found with simulated monitors on macOS 27.0, on 29 December 2026:

- macOS adds sizes of its own to a virtual display and may start with one. On a 4K monitor it
  picked 1920 x 1080 and scaled it up. With HiDPI on, 1440p and 4K monitors started at sizes
  that don't match their pixels. So the app picks the size itself.
- A mirrored display never counts as active (`CGDisplayIsActive`), but it can be captured.
- When mirroring starts, the changed areas macOS reports leave out the black bars beside the
  picture. The app starts a new capture whenever the size or the mirrored screen changes.
- SwiftPM stamps the oldest supported macOS as the app's SDK version. macOS 27 then draws the
  menu in an old style with square corners, so `scripts/package.sh` stamps the real one.

## Privacy

The dongle keeps showing the last picture until told otherwise, so the app turns the
monitor off before it stops capturing: on lock, screen sleep, user switching and quit.
If the app crashes, nothing reads the dongle's heartbeats and it resets itself.

## Resets while running

On 28 December 2026 the dongle reset itself four times while the app was running: 16:52:22,
17:09:43, 17:16:03 and 17:16:10. The rest of the dock stayed connected.

The dongle's reply buffer is 0x25a1 bytes (firmware `0x5f770`). Each reply takes 0x40d, so
9 fit. Frames, commands and the dongle's own heartbeat share it. The app allowed 16 packets
in flight, each wanting a reply.

The heartbeat timer (`0x60c94`) clears the "last one was read" signal first, then asks for
room. With no room it sends nothing and never tries again, so the next three ticks count as
missed and the dongle resets. InstantView allows 2 frames in flight, so it never fills up.

The app now allows 4 packets. `sm768-probe stress` tests the limit on the dongle. The log
has a "dongle:" line when a session ends. If the last heartbeat was about two seconds
before the end, this was the cause. If it was recent, look elsewhere.

Proven on the dongle with `sm768-probe stress`: with 16 in flight it reset after 7.4
seconds, 2.0 seconds after its last heartbeat. With 4 it ran for 25 seconds and 23,543
frames with no reply missing.

GPT 6.3 Astra found this. An earlier explanation here, about a gap in the queue code, was
wrong.

## Why dragging a window looks rough

Measured while dragging on 28 December 2026: about 290 MB/s, the most this link carries,
and about 47 frames a second. Each frame took about 20 ms to arrive, longer than one screen
refresh. Raw pixels go straight to the visible picture, so a refresh can show part of the
old window position and part of the new one.

The video plane (plane 5) keeps several whole frames and swaps between them. It takes
uncompressed 4:2:0 as format 0x10, 3.1 MB for a 1080p frame. Greys stay exact. Colour
detail is halved. `sm768-probe motion` compares the two. On the dongle it ran at 60 frames a
second with the right colours.

The first test on the dongle came out scrambled. The set-mode packet picks how that plane is
laid out in memory (byte 0x17 for the first view), and format 0x10 only fits one choice:

| Byte | Layout | Raw format that fits |
| --- | --- | --- |
| 0 | Tiles of 512 x 1024 bytes, 2048 bytes a row. InstantView uses it for 1080p | 0x12 |
| 1 | The same idea for 1440p and 4K | 0x11 |
| 2 | Plain rows. InstantView uses it for every other size | 0x10 |

The firmware sets the plane's row length when it handles "reset frame index" (0x45), so that
command must follow set mode. The RGB plane is plain rows whichever is chosen.

How our app switches:

1. Exact pixels are the default. The video plane takes over after three frames in a row that
   each change an eighth of the screen at close to 60 frames a second, or three quarters of
   it at any video frame rate. Only large changes are timed, so moving the pointer over a slow
   video doesn't make it look fast.
2. A new frame reaches the plane at the next refresh, but turning the plane on works at once.
   The app waits one refresh in between, or the end of the last drag would flash up.
3. When large changes stop for 0.15 s, the RGB plane is redrawn behind the video plane with
   plane 1. The last piece goes to plane 4, which brings it to the front.

Dragged on the BenQ, this held 60 frames a second and the switch wasn't noticeable.

## Not tested on a dongle

1. HiDPI, mirroring and turning off with the lid. HiDPI and mirroring pass tests with a
   simulated dongle.
2. Anything but one 1080p monitor at 60 Hz on one dock. The app only uses the first view, so a
   second monitor stays dark.
3. Dongles with the USB IDs `090c:0760` and `090c:0765`. InstantView looks for them too.
