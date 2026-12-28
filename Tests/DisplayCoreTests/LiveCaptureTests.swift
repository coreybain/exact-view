import AppKit
import SM768Protocol
import Testing
@testable import DisplayCore

/// Runs the real chain with only the dongle faked: virtual display, capture,
/// change detection, packets. Adds a screen to this Mac for a few seconds and
/// needs Screen Recording permission, so it only runs when asked:
///
///     INSTANTVIEW_LIVE=1 swift test --filter LiveCapture
@Suite(.enabled(if: ProcessInfo.processInfo.environment["INSTANTVIEW_LIVE"] == "1"))
struct LiveCaptureTests {
    @MainActor @Test func everyWindowArrivesWithExactPixels() async throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try #require(session?["CGSSessionScreenIsLocked"] == nil, "unlock this Mac first: macOS hides windows while locked")
        let mode = DisplayMode(width: 1920, height: 1080, refreshRate: 60)
        var monitor = try #require(MonitorInfo(edid: MonitorInfoTests().edid))
        monitor.name = "Instant View test"
        monitor.serialNumber = 999_001
        let display = try VirtualDisplay(monitor: monitor, mode: mode)
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("sender: \($0)") }
        let source = ScreenSource(onFrame: { sender.submit($0, changed: $1) }, onHidden: { _ in }, onFailure: { Issue.record("capture: \($0)") })
        try await source.start(display: display.id, mode: mode)
        #expect(source.showsEveryWindow, "the fallback can't show private windows")

        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        var screen: NSScreen?
        for _ in 0..<50 where screen == nil {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            screen = NSScreen.screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == display.id }
        }
        let target = try #require(screen, "the virtual display never became a screen")
        #expect(target.backingScaleFactor == 1, "one point must be one pixel")

        // Red and blue single-pixel columns, then noise. Any scaling, colour
        // conversion or chroma loss changes these values.
        let size = 512
        func pixel(_ x: Int, _ y: Int) -> UInt32 {
            y < 256 ? (x & 1 == 0 ? 0xFFFF_0000 : 0xFF00_00FF) : 0xFF00_0000 | (UInt32(x * 7919 + y * 104_729) &* 2_654_435_761) >> 8
        }
        let pixels = (0..<size * size).map { pixel($0 % size, $0 / size) }
        let space = try #require(target.colorSpace?.cgColorSpace)
        let image = try #require(pixels.withUnsafeBytes { bytes in
            CGDataProvider(data: Data(bytes) as CFData).flatMap {
                CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: space,
                        bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                        provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
        })
        let frame = NSRect(x: target.frame.minX + 100, y: target.frame.maxY - 200 - CGFloat(size), width: CGFloat(size), height: CGFloat(size))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        // As screenshot tools mark their crosshairs. A real monitor shows these.
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        window.colorSpace = target.colorSpace
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer?.contents = image
        view.layer?.magnificationFilter = .nearest
        window.contentView = view
        window.orderFrontRegardless()
        CATransaction.flush()
        // RunLoop.run alone doesn't handle window server events, so pump them.
        let deadline = Date(timeIntervalSinceNow: 3)
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }

        let shown = dongle.pixels
        var wrong = 0, worst = 0
        for y in 0..<size {
            for x in 0..<size {
                let actual = shown[(200 + y) * mode.width + 100 + x], expected = pixels[y * size + x]
                if actual & 0xFF_FFFF != expected & 0xFF_FFFF { wrong += 1 }
                for shift in [0, 8, 16] { worst = max(worst, abs(Int(actual >> shift & 0xFF) - Int(expected >> shift & 0xFF))) }
            }
        }
        #expect(wrong == 0, "\(wrong) of \(size * size) pixels differ, by up to \(worst) of 255")
        #expect(!dongle.pixels.contains(0xDEAD_BEEF), "part of the screen was never drawn")

        window.close()
        await source.stop()
        sender.stop()
    }
}
