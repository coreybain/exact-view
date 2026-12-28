import AppKit
import CoreGraphics
import DisplayCore
import Observation
import ServiceManagement
import SM768USB

/// Keeps the extra display running whenever it can be, and says why when it can't.
@MainActor @Observable
final class DisplayController {
    enum Status: Equatable {
        case off
        case noDongle
        case needsPermission
        case inUse(String)
        case connecting
        case connected(name: String, detail: String)
        case paused
        case failed(String)
    }

    static let instantViewBundleID = "com.SMI-Inc.InstantView"

    private(set) var status = Status.connecting {
        didSet { if status != oldValue { Log.write("\(status)") } }
    }
    private(set) var cpuPercent: Int?

    var isOn: Bool {
        didSet {
            UserDefaults.standard.set(isOn, forKey: "isOn")
            failures = 0
            retryAfter = .distantPast
            update()
        }
    }

    var opensAtLogin: Bool {
        didSet {
            guard opensAtLogin != oldValue, opensAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if opensAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    @ObservationIgnored private var session: DisplaySession?
    /// Kept for a few seconds after a failure, so windows don't jump to other
    /// screens if the dongle comes straight back.
    @ObservationIgnored private var spareScreen: (screen: ExtraScreen, until: Date)?
    /// Whether this session has shown anything. One that never did mustn't extend
    /// the time windows spend on a screen nobody can see.
    @ObservationIgnored private var hasShownPicture = false
    @ObservationIgnored private var pictureIsOn = false
    /// The picture was forbidden since it was last allowed, so it needs a pause()
    /// and a fresh start, even if the Mac has been unlocked again already.
    @ObservationIgnored private var pictureWasForbidden = false
    /// Counts sessions, so a late failure can't end the wrong one.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingFailure: (generation: Int, error: Error)?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherPass = false
    @ObservationIgnored private var isLocked = false
    @ObservationIgnored private var isSwitchedOut = false
    @ObservationIgnored private var screensAreAsleep = false
    @ObservationIgnored private var isQuitting = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var lastFailure = ""
    @ObservationIgnored private var askedForPermission = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var panelMeter = CPUMeter()
    @ObservationIgnored private var logMeter = CPUMeter()

    init() {
        UserDefaults.standard.register(defaults: ["isOn": true])
        isOn = UserDefaults.standard.bool(forKey: "isOn")
        opensAtLogin = SMAppService.mainApp.status == .enabled
        watchLockAndSleep()
        // Finds a dongle that was plugged in, or freed by another app.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logStatistics()
                self?.update()
            }
        }
        timer?.tolerance = 1
        update()
    }

    private func watchLockAndSleep() {
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (DisplayController) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.update()
                }
            }
        }
        // The app may start while the Mac is already locked.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        isLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        isSwitchedOut = !(session?[kCGSessionOnConsoleKey as String] as? Bool ?? true)

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.isSwitchedOut = true }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.isSwitchedOut = false }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.screensAreAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.screensAreAsleep = false }
        let system = DistributedNotificationCenter.default()
        observe(system, Notification.Name("com.apple.screenIsLocked")) { $0.isLocked = true }
        observe(system, Notification.Name("com.apple.screenIsUnlocked")) { $0.isLocked = false }
    }

    /// Brings the display in line with what's wanted. Safe to call at any time.
    func update() {
        // Don't wait for the worker to hide something private.
        if !wantsPicture {
            pictureWasForbidden = true
            session?.forbidPicture()
        }
        guard worker == nil else {
            needsAnotherPass = true
            return
        }
        worker = Task {
            repeat {
                needsAnotherPass = false
                await step()
            } while needsAnotherPass
            worker = nil
        }
    }

    private var mustHidePicture: Bool { isLocked || isSwitchedOut || screensAreAsleep }
    private var wantsPicture: Bool { isOn && !isQuitting && !mustHidePicture }

    /// Only ever runs inside `worker`, so nothing here overlaps.
    private func step() async {
        if let failure = pendingFailure {
            pendingFailure = nil
            if failure.generation == generation, session != nil, !isQuitting { return await fail(failure.error) }
        }
        if let spareScreen, !isOn || isQuitting || Date() > spareScreen.until { self.spareScreen = nil }
        if let session { await step(session) } else if !isQuitting { await connect() }
    }

    private func step(_ session: DisplaySession) async {
        do {
            if !isOn || isQuitting {
                self.session = nil
                await session.stop()
                if !isQuitting { status = .off }
            } else if pictureIsOn, pictureWasForbidden {
                pictureIsOn = false
                try await session.pause()
                needsAnotherPass = true
            } else if mustHidePicture {
                status = .paused
            } else if !pictureIsOn {
                pictureIsOn = true
                pictureWasForbidden = false
                session.allowPicture()
                try await session.resume()
                guard !pictureWasForbidden, pendingFailure == nil else { return needsAnotherPass = true }
                failures = 0
                hasShownPicture = true
                spareScreen = nil
                Log.write(session.showsEveryWindow ? "showing every window" : "fallback capture: private windows are missing")
                show(session)
            }
        } catch { await fail(error) }
    }

    private func connect() async {
        guard isOn else { return status = .off }
        guard !mustHidePicture else { return status = .paused }
        guard Dongle.isConnected() else {
            failures = 0
            retryAfter = .distantPast
            return status = .noDongle
        }
        guard CGPreflightScreenCaptureAccess() else {
            status = .needsPermission
            if !askedForPermission {
                askedForPermission = true
                CGRequestScreenCaptureAccess()
            }
            return
        }
        if let owner = Dongle.currentOwner() {
            return status = .inUse(owner.contains("InstantV") ? "InstantView" : "another app")
        }
        guard Date() >= retryAfter else { return status = .failed(lastFailure) }
        status = .connecting
        generation += 1
        pictureIsOn = false
        hasShownPicture = false
        do {
            session = try await DisplaySession.open(reusing: spareScreen?.screen) { [weak self, generation] error in
                Task { @MainActor in
                    self?.pendingFailure = (generation, error)
                    self?.update()
                }
            }
            needsAnotherPass = true // Shows the picture, unless something changed.
        } catch { await fail(error) }
    }

    private func show(_ session: DisplaySession) {
        status = .connected(
            name: session.monitor.name,
            detail: "\(session.mode.width) × \(session.mode.height), \(session.mode.refreshRate) Hz"
        )
    }

    private func fail(_ error: Error) async {
        Log.write("session ended: \(error)")
        if let session {
            Log.write("dongle: \(session.healthSummary)")
            if hasShownPicture { spareScreen = (session.screen, Date(timeIntervalSinceNow: 10)) }
            self.session = nil
            await session.stop()
        }
        failures += 1
        retryAfter = Date(timeIntervalSinceNow: min(pow(2, Double(failures)), 30))
        lastFailure = String(describing: error)
        status = .failed(lastFailure)
    }

    // MARK: Actions

    func quitInstantView() {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.instantViewBundleID).forEach { $0.terminate() }
    }

    func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func openDisplaySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
    }

    /// Turns the monitor off cleanly before the app quits.
    func shutDown() async {
        isQuitting = true
        timer?.invalidate()
        update()
        while let worker { await worker.value }
    }

    /// For tuning: `defaults write com.coreybaines.instant-view logStatistics -bool true`
    private func logStatistics() {
        guard UserDefaults.standard.bool(forKey: "logStatistics"), let session else { return }
        let (frames, video, bytes) = session.takeStatistics()
        let cpu = logMeter.percent()
        if frames > 0 { Log.write("last 2 s: \(frames) frames, \(video) as video, \(bytes / 1000) KB, \(cpu ?? 0)% CPU") }
    }

    /// Call while the panel is open. Changing the figure redraws the menu, which
    /// costs more than measuring it.
    func refreshCPU() {
        let percent = panelMeter.percent()
        if percent != cpuPercent { cpuPercent = percent }
    }
}

/// This app's share of one CPU core between calls.
private struct CPUMeter {
    private var last: (time: Double, at: Date)?

    mutating func percent() -> Int? {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let time = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        defer { last = (time, Date()) }
        guard let last else { return nil }
        return Int((100 * (time - last.time) / max(Date().timeIntervalSince(last.at), 0.1)).rounded())
    }
}
