import CoreGraphics
import Foundation
import SM768Protocol
import SM768USB

public enum SessionError: Error, CustomStringConvertible {
    case noMonitor
    case noUsableMode
    case virtualDisplay(String)
    case capture(String)

    public var description: String {
        switch self {
        case .noMonitor: "No monitor is plugged into the dongle."
        case .noUsableMode: "The monitor offers no resolution this app can use."
        case .virtualDisplay(let reason): "Couldn't create the extra display: \(reason)."
        case .capture(let reason): "Couldn't capture the extra display: \(reason)."
        }
    }
}

/// The extra screen, apart from the dongle that shows it. While something holds
/// this, the screen stays and windows keep their places.
public final class ExtraScreen: @unchecked Sendable {
    let display: VirtualDisplay
    let monitor: MonitorInfo
    let mode: DisplayMode
    public let hiDPI: Bool

    init(monitor: MonitorInfo, mode: DisplayMode, hiDPI: Bool, mirrored: Bool) throws {
        display = try VirtualDisplay(monitor: monitor, mode: mode, hiDPI: hiDPI)
        (self.monitor, self.mode, self.hiDPI) = (monitor, mode, hiDPI)
        if mirrored { display.setMirrored(true) }
    }

    /// The screen whose picture shows here. While mirroring, that is another one.
    public var visibleID: CGDirectDisplayID {
        let source = CGDisplayMirrorsDisplay(display.id)
        return source == kCGNullDirectDisplay ? display.id : source
    }
    /// Whether this screen and another show the same picture.
    public var isMirrored: Bool { display.isMirrored }
    /// Takes up to 2 seconds. Don't call it on the main thread.
    public func setMirrored(_ mirrored: Bool) { display.setMirrored(mirrored) }
}

/// One running connection from a virtual display to the monitor on the dongle.
///
/// It opens with the monitor off. Call allowPicture() and then resume() to show
/// something. Call resume(), recapture(), pause() and stop() one at a time.
public final class DisplaySession: @unchecked Sendable {
    public var monitor: MonitorInfo { screen.monitor }
    public var mode: DisplayMode { screen.mode }
    /// Pass this to open() to reconnect without moving windows.
    public let screen: ExtraScreen

    private let dongle: Dongle
    private let output: Output
    private let sender: FrameSender
    private let gate: PictureGate
    private let ending: Ending
    private var source: ScreenSource?
    private var capturedLayout: VirtualDisplay.Layout?

    /// `onEnd` is called once if the session later fails by itself. Call stop()
    /// after that too. `previous` is used again if the same monitor is back.
    public static func open(reusing previous: ExtraScreen?, hiDPI: Bool, mirrored: Bool, onEnd: @escaping @Sendable (Error) -> Void) async throws -> DisplaySession {
        let session = try await onBlockingQueue { try DisplaySession(reusing: previous, hiDPI: hiDPI, mirrored: mirrored, ending: Ending(onEnd)) }
        session.watchMonitor()
        return session
    }

    private init(reusing previous: ExtraScreen?, hiDPI: Bool, mirrored: Bool, ending: Ending) throws {
        let dongle = try Dongle()
        do {
            _ = try dongle.begin()
            let output = try Self.connectedOutput(dongle)
            guard case .edid(_, let edid) = try dongle.perform(.edid, Packet.edidRequest(output)),
                  let monitor = MonitorInfo(edid: edid),
                  case .modeList(let modes) = try dongle.perform(.modeList, Packet.modeListRequest(output)) else { throw SessionError.noMonitor }
            guard let mode = Self.bestMode(modes) else { throw SessionError.noUsableMode }
            // An earlier session may have crashed and left a picture up.
            try dongle.perform(.monitorPower, Packet.monitorPower(on: false, output: output, view: .first))
            try dongle.setMode(mode, on: output)
            if let previous, previous.monitor == monitor, previous.mode == mode, previous.hiDPI == hiDPI {
                screen = previous
            } else {
                screen = try ExtraScreen(monitor: monitor, mode: mode, hiDPI: hiDPI, mirrored: mirrored)
            }
            let sender = FrameSender(sink: dongle, mode: mode) { ending.report($0) }
            gate = PictureGate(monitor: .init(
                submit: { try dongle.submit(.monitorPower, Packet.monitorPower(on: $0, output: output, view: .first)) },
                confirm: { try dongle.confirm(.monitorPower, timeout: 1) },
                requirePicture: { sender.requireFullFrame() },
                waitForPicture: { try sender.waitForFullFrame(timeout: 5) }
            )) { ending.report($0) }
            (self.dongle, self.output, self.sender, self.ending) = (dongle, output, sender, ending)
        } catch {
            dongle.hangUp()
            throw error
        }
    }

    private static func connectedOutput(_ dongle: Dongle) throws -> Output {
        let reply = try? dongle.wait(for: "monitor report", timeout: 3) { if case .monitorsChanged = $0 { true } else { false } }
        guard case .monitorsChanged(let outputs)? = reply,
              let output = [Output.hdmi, .displayPort, .dvi, .crt].first(where: outputs.contains) else { throw SessionError.noMonitor }
        return output
    }

    /// The first mode is the monitor's preferred one. The dongle's copy engine
    /// needs rows that are a multiple of 16 pixels.
    static func bestMode(_ modes: [DisplayMode]) -> DisplayMode? {
        modes.first { $0.bitsPerPixel == 32 && $0.width % 16 == 0 && (640...4096).contains($0.width) && (480...2160).contains($0.height) && $0.refreshRate > 0 }
    }

    /// Permits a picture, until forbidPicture() or pause(). Returns at once.
    public func allowPicture() { gate.allow() }

    /// Turns the monitor off and cancels any switch-on in progress. Returns at
    /// once, so it can run the moment the Mac locks. Follow it with pause().
    public func forbidPicture() { gate.forbid() }

    /// Starts capturing, and turns the monitor on once it holds a whole new
    /// picture, unless forbidPicture() was called since allowPicture().
    public func resume() async throws {
        try await capture()
        _ = try await Self.onBlockingQueue { [gate] in try gate.light() }
    }

    /// Whether the screen was mirrored or changed size since the capture began.
    public var needsRecapture: Bool { source != nil && screen.display.layout != capturedLayout }

    /// Starts the capture again, with the monitor still on. A new capture begins
    /// with a whole picture.
    public func recapture() async throws {
        await source?.stop()
        // macOS may have blanked the display while it changed. The old capture
        // can't report the end of that any more.
        gate.setHidden(false)
        try await capture()
        _ = try await Self.onBlockingQueue { [gate] in try gate.light() }
    }

    private func capture() async throws {
        capturedLayout = screen.display.layout
        let source = ScreenSource(
            onFrame: { [sender] in sender.submit($0, changed: $1) },
            onHidden: { [weak self] in self?.contentHidden($0) },
            onFailure: { [ending] in ending.report($0) }
        )
        self.source = source
        try await source.start(display: screen.display.id, mode: mode)
    }

    /// macOS blanked or suspended the display, or is about to show it again.
    private func contentHidden(_ hidden: Bool) {
        gate.setHidden(hidden)
        guard !hidden else { return }
        DispatchQueue.global(qos: .userInitiated).async { [gate, ending] in
            do { try gate.light() } catch { ending.report(error) }
        }
    }

    /// Turns the monitor off, then stops capturing. The display stays, so
    /// windows keep their places. Used while the Mac is locked or its screens
    /// are asleep. macOS blocks Apple Watch unlock while something is capturing.
    public func pause() async throws {
        let result: Result<Void, Error>
        do {
            result = .success(try await Self.onBlockingQueue { [gate] in try gate.forbidAndConfirm() })
        } catch {
            result = .failure(error)
            // Can't reach the monitor. Hang up now, so the dongle resets itself
            // even if stopping the capture takes a while.
            _ = try? await Self.onBlockingQueue { [dongle] in dongle.close() }
        }
        await source?.stop()
        source = nil
        try result.get()
    }

    /// Turns the monitor off and frees the dongle. The extra display goes once
    /// nothing holds `screen`.
    public func stop() async {
        ending.cancel()
        try? await pause()
        _ = try? await Self.onBlockingQueue { [dongle, sender] in
            dongle.hangUp() // First, so a stuck transfer can't hold up the sender.
            sender.stop()
        }
    }

    /// Whether apps' private windows, such as screenshot crosshairs, are shown too.
    public var showsEveryWindow: Bool { source?.showsEveryWindow ?? false }

    public var healthSummary: String { dongle.healthSummary }

    public var totals: SentTotals { sender.totals }

    /// Ends the session when the cable or the dongle is pulled.
    private func watchMonitor() {
        let thread = Thread { [dongle, output, ending] in
            while !ending.isOver {
                do {
                    let reply = try dongle.wait(for: "monitor change", timeout: 1) { if case .monitorsChanged = $0 { true } else { false } }
                    if case .monitorsChanged(let outputs) = reply, !outputs.contains(output) { ending.report(SessionError.noMonitor) }
                } catch DongleError.timedOut {
                    continue
                } catch {
                    ending.report(error)
                }
            }
        }
        thread.name = "exact-view.monitor-watch"
        thread.start()
    }

    /// USB calls block, so they stay off Swift's shared threads.
    private static func onBlockingQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
    }
}

/// Reports the first failure and ignores the rest.
final class Ending: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Error) -> Void)?

    init(_ handler: @escaping @Sendable (Error) -> Void) { self.handler = handler }

    var isOver: Bool { lock.withLock { handler == nil } }
    func cancel() { lock.withLock { handler = nil } }

    func report(_ error: Error) {
        let handler = lock.withLock {
            defer { self.handler = nil }
            return self.handler
        }
        handler?(error)
    }
}
