import AppKit
import SM768Protocol
import Testing
@testable import DisplayCore

/// Runs the real chain with only the dongle faked: virtual display, capture,
/// change detection, packets. Adds screens to this Mac for half a minute and
/// needs Screen Recording permission, so it only runs when asked:
///
///     EXACTVIEW_LIVE=1 swift test --filter LiveCapture
@Suite(.enabled(if: ProcessInfo.processInfo.environment["EXACTVIEW_LIVE"] == "1"))
@MainActor struct LiveCaptureTests {
    let mode = DisplayMode(width: 1920, height: 1080, refreshRate: 60)

    private final class Outcome<Value>: @unchecked Sendable {
        let lock = NSLock()
        var result: Result<Value, Error>?
    }

    /// One test, because AppKit sometimes stops the main loop. Between tests that is
    /// the test runner's own, and the run would end without a word.
    @Test func realScreensArriveExactly() throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try #require(session?["CGSSessionScreenIsLocked"] == nil, "unlock this Mac first: macOS hides windows while locked")
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        for hiDPI in [false, true] {
            try checkWindow(hiDPI: hiDPI)
            for (width, height) in [(1920, 1080), (2560, 1440), (3840, 2160)] { try checkSize(width, height, hiDPI: hiDPI) }
        }
        try checkMirroring()
        wait(1)
    }

    /// Handles window server events, which nothing else does in a test. It always
    /// runs a loop of its own, so AppKit has no other to stop.
    func wait(_ seconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    while let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                }
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    /// Runs work off the main thread, as the app does. macOS only tells a process
    /// about a new screen while its main thread is free.
    @discardableResult
    func finish<Value>(_ work: @escaping @Sendable () async throws -> Value) throws -> Value {
        let outcome = Outcome<Value>()
        Task.detached {
            let result: Result<Value, Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            outcome.lock.withLock { outcome.result = result }
        }
        while true {
            wait(0.02)
            if let result = outcome.lock.withLock({ outcome.result }) { return try result.get() }
        }
    }

    func display(_ serial: UInt32, _ mode: DisplayMode, hiDPI: Bool = false) throws -> VirtualDisplay {
        var monitor = try #require(MonitorInfo(edid: MonitorInfoTests().edid))
        (monitor.name, monitor.serialNumber) = ("Exact View test", serial)
        return try finish { [monitor] in try VirtualDisplay(monitor: monitor, mode: mode, hiDPI: hiDPI) }
    }

    func checkSize(_ width: Int, _ height: Int, hiDPI: Bool) throws {
        let display = try display(999_010, DisplayMode(width: width, height: height, refreshRate: 60), hiDPI: hiDPI)
        let scale = hiDPI ? 2 : 1
        #expect(display.layout == .init(source: 0, width: width / scale, pixelWidth: width))
    }

    func checkMirroring() throws {
        // Another shape than the one it is shown on, so there are black bars.
        let other = try display(999_011, DisplayMode(width: 1440, height: 1080, refreshRate: 60))
        let display = try display(999_012, mode)
        let apart = display.layout
        for mirrored in [true, false] {
            try finish { display.setMirrored(mirrored) }
            #expect(display.isMirrored == mirrored)
            #expect((display.layout == apart) != mirrored, "the app relies on this to start a new capture")
            let dongle = FakeDongle(width: mode.width, height: mode.height)
            let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("sender: \($0)") }
            let source = ScreenSource(onFrame: { sender.submit($0, changed: $1) }, onHidden: { _ in }, onFailure: { Issue.record("capture: \($0)") })
            try finish { [mode] in try await source.start(display: display.id, mode: mode) }
            #expect(source.showsEveryWindow, "the fallback can't show private windows")
            wait(2)
            #expect(!dongle.pixels.contains(0xDEAD_BEEF), "part of the screen was never drawn")
            try finish { await source.stop() }
            sender.stop()
        }
        withExtendedLifetime(other) {}
    }

    func checkWindow(hiDPI: Bool) throws {
        let display = try display(999_001, mode, hiDPI: hiDPI)
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("sender: \($0)") }
        let source = ScreenSource(onFrame: { sender.submit($0, changed: $1) }, onHidden: { _ in }, onFailure: { Issue.record("capture: \($0)") })
        try finish { [mode] in try await source.start(display: display.id, mode: mode) }
        #expect(source.showsEveryWindow, "the fallback can't show private windows")

        var screen: NSScreen?
        for _ in 0..<50 where screen == nil {
            wait(0.05)
            screen = NSScreen.screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == display.id }
        }
        let target = try #require(screen, "the virtual display never became a screen")
        let scale: CGFloat = hiDPI ? 2 : 1
        #expect(target.backingScaleFactor == scale)

        // Red and blue single-pixel columns, then noise. Any scaling, colour
        // conversion or chroma loss changes these values.
        let size = 384
        func pixel(_ x: Int, _ y: Int) -> UInt32 {
            y < size / 2 ? (x & 1 == 0 ? 0xFFFF_0000 : 0xFF00_00FF) : 0xFF00_0000 | (UInt32(x * 7919 + y * 104_729) &* 2_654_435_761) >> 8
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
        // At the left edge, away from any dialogs in the middle.
        let (left, top) = (8, 100)
        let points = CGFloat(size) / scale
        let frame = NSRect(x: target.frame.minX + CGFloat(left) / scale, y: target.frame.maxY - CGFloat(top) / scale - points, width: points, height: points)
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
        wait(3)

        let shown = dongle.pixels
        var wrong = 0, worst = 0, area = CGRect.null
        for y in 0..<size {
            for x in 0..<size {
                let actual = shown[(top + y) * mode.width + left + x], expected = pixels[y * size + x]
                if actual & 0xFF_FFFF != expected & 0xFF_FFFF {
                    wrong += 1
                    area = area.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
                for shift in [0, 8, 16] { worst = max(worst, abs(Int(actual >> shift & 0xFF) - Int(expected >> shift & 0xFF))) }
            }
        }
        #expect(wrong == 0, "HiDPI \(hiDPI): \(wrong) of \(size * size) pixels differ, by up to \(worst) of 255, within \(area). Is something covering the window?")
        #expect(!dongle.pixels.contains(0xDEAD_BEEF), "part of the screen was never drawn")

        window.close()
        try finish { await source.stop() }
        sender.stop()
    }
}
