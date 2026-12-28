import Foundation

/// Decides when the monitor may be on.
///
/// It lights up only once the dongle holds a whole picture captured since the
/// last interruption. Any interruption cancels a switch-on, right up to the moment
/// its command is queued.
final class PictureGate: @unchecked Sendable {
    struct Monitor {
        /// Queues a power command. Must return quickly.
        var submit: (Bool) throws -> Void
        /// Waits for the monitor to accept it.
        var confirm: () throws -> Void
        /// Makes waitForPicture ignore everything drawn so far.
        var requirePicture: () -> Void
        var waitForPicture: () throws -> Void
    }

    private let monitor: Monitor
    private let onFailure: (Error) -> Void
    /// Power commands run here, in the order they were decided.
    private let queue = DispatchQueue(label: "instant-view.power", qos: .userInitiated)

    private let lock = NSLock()
    private var isAllowed = false
    private var isHidden = false
    /// Goes up with every change. A switch-on is only valid for the version it
    /// started with.
    private var version = 0

    init(monitor: Monitor, onFailure: @escaping (Error) -> Void) {
        self.monitor = monitor
        self.onFailure = onFailure
    }

    /// Permits a picture. Nothing lights up until light().
    func allow() {
        // Before the change below, so no light() can settle for an older picture.
        monitor.requirePicture()
        lock.withLock { (isAllowed, isHidden, version) = (true, false, version + 1) }
    }

    /// Withdraws permission. Returns at once, with the switch-off on its way.
    func forbid() {
        let wasAllowed = lock.withLock {
            defer { (isAllowed, version) = (false, version + 1) }
            return isAllowed
        }
        if wasAllowed { switchOff() }
    }

    /// Withdraws permission and waits until the monitor confirms it is off.
    func forbidAndConfirm() throws {
        lock.withLock { (isAllowed, version) = (false, version + 1) }
        try queue.sync {
            // One lost reply shouldn't end the session, so try twice.
            do { try switchOffNow() } catch { try switchOffNow() }
        }
    }

    /// macOS blanked the display, or is showing it again. Call light() after false.
    func setHidden(_ hidden: Bool) {
        if !hidden { monitor.requirePicture() }
        lock.withLock { (isHidden, version) = (hidden, version + 1) }
        if hidden { switchOff() }
    }

    /// Waits for a whole picture, then switches the monitor on if nothing has
    /// changed meanwhile. Returns whether it did.
    @discardableResult
    func light() throws -> Bool {
        guard let started = lock.withLock({ isAllowed && !isHidden ? version : nil }) else { return false }
        do { try monitor.waitForPicture() } catch {
            guard lock.withLock({ version == started }) else { return false }
            throw error
        }
        return try queue.sync {
            // Queue the command while holding the lock. forbid() then either comes
            // first and stops it, or comes after and its switch-off follows at once.
            let submitted = try lock.withLock {
                guard version == started else { return false }
                try monitor.submit(true)
                return true
            }
            if submitted { try monitor.confirm() }
            return submitted
        }
    }

    private func switchOff() {
        queue.async { [self] in
            do { try switchOffNow() } catch { onFailure(error) }
        }
    }

    private func switchOffNow() throws {
        try monitor.submit(false)
        try monitor.confirm()
    }
}
