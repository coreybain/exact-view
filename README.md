<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="">
</p>

<h1 align="center">Exact View</h1>

<p align="center">
  A Mac menu bar app that runs an extra monitor through a Silicon Motion SM768 USB dongle.<br>
  It sends exact pixels, so text stays as sharp as on a monitor plugged straight in.
</p>

<p align="center">
  <img src="docs/images/benq-test-chart.jpg" width="760" alt="A BenQ monitor showing a test chart with colour bars, gradients and single-pixel stripes">
</p>

<p align="center">
  <em>The test chart on a BenQ GC2870, through the dongle. The blocks at the top are single-pixel stripes and checks: black and white, red and blue, red and green.</em>
</p>

## Why this exists

An M1 MacBook Pro runs one external monitor. A USB dongle with an SM768 chip adds another,
using the chip maker's app, InstantView. That app halves the colour detail and compresses
every change as a JPEG, so coloured text smears.

The dongle also accepts plain, uncompressed pixels. InstantView never uses that. This app does.

| Exact pixels | Half colour detail |
| --- | --- |
| ![Coloured code with clean edges](docs/images/text-exact.png) | ![The same code with smeared, darker edges around the coloured letters](docs/images/text-half-colour.png) |

The same text, ten times larger. These are computed, not photographed. JPEG adds a little
more noise on top.

## What it does

- **Exact pixels when things are still.** Text, small changes and a 30 fps video in a window
  all arrive uncompressed.
- **Smooth dragging.** A big window moves at 60 frames a second. While it moves, colour has
  half the detail. Exact pixels return about 0.15 seconds after it stops.
- **Extend or mirror.** Use the monitor as extra space, or show the main screen's picture
  on it too.
- **HiDPI.** Everything is drawn twice as big and still matches the monitor pixel for pixel.
  It suits 1440p and 4K monitors. On a 1080p one it leaves room for 960 x 540.
- **Live stats.** A small strip on the monitor shows the picture mode, frames a second, USB
  traffic and CPU use. It's off until you turn it on.
- **Follows the lid.** The monitor can turn off while your MacBook's lid is closed.
- **Screenshot tools work.** Crosshairs and other overlays that apps hide from screen
  recording still show up, as they do on a normal monitor.
- **Built to keep your screen private.** The app turns the monitor off when your Mac locks,
  sleeps or switches user, and back on when you return. If the app crashes, the dongle clears
  the picture by itself in about 3 seconds.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.png">
    <img src="docs/images/menu-light.png" width="358" alt="The menu: monitor name and size, live stats, extend or mirror, stats on screen, HiDPI, lid and login options">
  </picture>
</p>

Measured on an M1 MacBook Pro with one 1080p 60 Hz monitor:

| What | Result |
| --- | --- |
| Dragging a large window | 60 frames a second |
| CPU, quiet desktop | about 1% of one core |
| CPU, dragging a large window | about 22% of one core |
| Small change, sent and drawn | about 1.3 ms |

## Will it work with my dongle?

Plug it in and run this in Terminal:

```sh
ioreg -p IOUSB -w0 | grep "SMI USB Display"
```

If it prints a line, you have a Silicon Motion display dongle and it's worth trying. The app
looks for USB ID `090c:0768`.

So far it has run on **one dongle, one monitor and one Mac**. Here is what to expect elsewhere:

| Setup | Status |
| --- | --- |
| Hyper dock, 1080p 60 Hz monitor, M1 MacBook Pro, macOS 27.0 | Works |
| Other docks and dongles with ID `090c:0768` | Should work, not tested |
| Other monitors up to 1920 x 1200 | Should work, not tested |
| 2560 x 1440 | Exact pixels, but large movement drops to about 20 frames a second. Not tested |
| 4K | The same, at about 9 frames a second. Not tested |
| Two monitors on one dongle | Only one lights up |
| Dongles with ID `090c:0760` or `090c:0765` | Not detected, though InstantView supports them |
| macOS 15 and 26 | Should run, not tested |
| Intel Macs | Not tested |
| Mirroring and HiDPI | Pass tests with a simulated dongle, not tried on a real one yet |
| Turning off with the lid closed | Not tested |
| Rotation | Not supported |

## Install

There's no ready-made download yet, so you need Xcode to build it.

```sh
git clone https://github.com/coreybain/exact-view.git
cd exact-view
scripts/package.sh
cp -R "dist/Exact View.app" /Applications/
open "/Applications/Exact View.app"
```

1. Quit InstantView first and stop it opening at login. Only one app can use the dongle.
2. Allow Screen Recording when macOS asks, then reopen the app. It needs this to read the
   picture of the extra screen.
3. Look for the two-screens icon in the menu bar.

macOS forgets that permission each time you rebuild, unless you sign the app with your own
certificate: `SIGN_ID="Apple Development: ..." scripts/package.sh`.

To go back, quit the app, delete it and open InstantView again. Nothing on the dongle changes.

## How it works

```mermaid
flowchart LR
  A["Virtual display<br>macOS sees a real monitor"] --> B["Capture<br>only what changed"]
  B --> C{"Something large<br>moving?"}
  C -- No --> D["Exact pixels<br>changed areas only"]
  C -- Yes --> E["Whole frames<br>half colour detail, 60 fps"]
  D --> F["USB dongle"]
  E --> F
  F --> G["Monitor"]
```

USB carries about 300 MB a second here. A full 1080p frame of exact pixels is 8.3 MB, so the
link fits 36 of those a second. That's plenty for typing and scrolling, but not for dragging a
big window.

The dongle has two layers, one for exact pixels and one for video. When something large moves,
the app switches to the video layer, where a whole frame is 3.1 MB. When it stops, the app
redraws the exact layer out of sight and swaps it back in.

Getting the video layer right took a couple of tries. This was the first one:

<p align="center">
  <img src="docs/images/first-video-attempt.jpg" width="560" alt="The BenQ showing the test picture scrambled into four columns of grey stripes">
</p>

The whole picture is there. The dongle was reading it back as tiles 512 pixels wide, and the
app had sent plain rows.

[How InstantView works](docs/how-instantview-works.md) has the packet formats, limits and
measurements.

## Is it safe?

- The dongle also has commands that rewrite its firmware. This app doesn't include them, and a
  test fails if anyone adds one.
- The app has no network code, and it doesn't save anything it captures.
- It relies on private and retired parts of macOS for the extra screen and for capture. A macOS
  update could break it.

## Help test it

Reports from other docks, monitors and Macs are the most useful thing you can send. Quit both
apps, run this, and open an issue with the output, your dock's name and your macOS version:

```sh
swift run -c release sm768-probe info
```

If something goes wrong, add the log from `~/Library/Logs/Exact View.log`.

## Working on the code

`swift test` runs the tests. They use a simulated dongle, so you don't need a real one.

| Folder | What's in it |
| --- | --- |
| `Sources/SM768Protocol` | Packet layouts |
| `Sources/SM768USB` | Talking to the dongle |
| `Sources/DisplayCore` | Extra screen, capture, change detection and sending |
| `Sources/ExactView` | The menu bar app |
| `Sources/sm768-probe` | Command line tool for testing a real dongle |

## See also

[OpenSM768](https://github.com/IsraelAraujo70/open-sm768) drives the same chip using the
Mac's hardware JPEG encoder. It uses less CPU during full-screen motion and supports two
monitors, with half the colour detail all the time. If you need the second monitor, try that one.

## Licence

[MIT](LICENSE). You can use, change and share the code, as long as you keep the licence with it.

---

This project isn't affiliated with Silicon Motion. InstantView is their app.
