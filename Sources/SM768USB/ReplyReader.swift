import Foundation
import IOKit
import IOUSBHost
import SM768Protocol

/// Keeps one read pending on the interrupt endpoint and queues what arrives.
///
/// It holds no reference to `Dongle`, so dropping the last `Dongle` still runs
/// its deinit and closes the connection.
final class ReplyReader: @unchecked Sendable {
    private let pipe: IOUSBHostPipe
    /// Guards everything below. Reads are submitted while holding it, so none can
    /// start after stop() has set `stopped`.
    private let condition = NSCondition()
    private var pending: [Reply] = []
    /// The dongle finishes raw frames in order, so the newest index covers the rest.
    private var lastRawFrame: UInt32 = 0
    private var lastHeartbeatAt: Date?
    private var lastReplyAt = Date()
    private var stopped = false
    private var readIsPending = false
    private var failures = 0
    private var failure: String?

    init(pipe: IOUSBHostPipe) {
        self.pipe = pipe
    }

    var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    func start() {
        condition.lock()
        submitRead()
        condition.unlock()
    }

    /// Returns false if it had already stopped. Waits for the last read to end.
    func stop() -> Bool {
        condition.lock()
        let wasStopped = stopped
        stopped = true
        condition.broadcast()
        condition.unlock()
        guard !wasStopped else { return false }
        try? pipe.__abort(with: .synchronous)
        let deadline = Date(timeIntervalSinceNow: 2)
        condition.lock()
        while readIsPending, condition.wait(until: deadline) {}
        condition.unlock()
        return true
    }

    func wait(for what: String, timeout: TimeInterval, where matches: (Reply) -> Bool) throws -> Reply {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let index = pending.firstIndex(where: matches) { return pending.remove(at: index) }
            if let failure { throw DongleError.usb(failure) }
            guard !stopped, condition.wait(until: deadline) else { throw DongleError.timedOut(what) }
        }
    }

    func waitForRawFrame(_ index: UInt32, timeout: TimeInterval) throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while lastRawFrame < index {
            if let failure { throw DongleError.usb(failure) }
            guard !stopped, condition.wait(until: deadline) else { throw DongleError.timedOut("raw frame \(index)") }
        }
    }

    /// Makes every wait throw, because an answer can no longer be expected.
    func fail(_ error: Error) {
        condition.lock()
        if failure == nil { failure = "\(error)" }
        condition.broadcast()
        condition.unlock()
    }

    /// If heartbeats stopped about two seconds before the dongle left, it reset
    /// itself because it couldn't send them. If not, something else happened.
    var summary: String {
        condition.lock()
        defer { condition.unlock() }
        func age(_ date: Date?) -> String { date.map { String(format: "%.1f s ago", Date().timeIntervalSince($0)) } ?? "never" }
        return "last heartbeat \(age(lastHeartbeatAt)), last reply \(age(lastReplyAt))"
    }

    func forgetRawFrames() {
        condition.lock()
        lastRawFrame = 0
        condition.unlock()
    }

    func discard(where matches: (Reply) -> Bool) {
        condition.lock()
        pending.removeAll(where: matches)
        condition.unlock()
    }

    /// Call with `condition` held.
    private func submitRead() {
        guard !stopped, failure == nil, let buffer = NSMutableData(length: 0x400) else { return }
        do {
            // Interrupt pipes do not allow a timeout. stop() aborts this read.
            try pipe.enqueueIORequest(with: buffer, completionTimeout: 0) { status, count in
                self.finishRead(buffer, status: status, count: count)
            }
            readIsPending = true
        } catch {
            failure = "reading replies failed: \(describe(error))"
            condition.broadcast()
        }
    }

    private func finishRead(_ buffer: NSMutableData, status: IOReturn, count: Int) {
        let reply = status == kIOReturnSuccess ? Reply([UInt8](Data(bytes: buffer.bytes, count: count))) : nil
        condition.lock()
        defer { condition.unlock() }
        readIsPending = false
        if reply != nil { lastReplyAt = Date() }
        if reply == .heartbeat { lastHeartbeatAt = Date() }
        switch reply {
        case .frameDone(Reply.rawFrameSource, let index)?: lastRawFrame = max(lastRawFrame, index)
        case .frameDone?, .heartbeat?, nil: break
        case let reply?:
            pending.append(reply)
            if pending.count > 64 { pending.removeFirst(pending.count - 64) }
        }
        failures = status == kIOReturnSuccess ? 0 : failures + 1
        if failures > 10 {
            failure = String(format: "reading replies failed: 0x%08x", UInt32(bitPattern: status))
        }
        submitRead()
        condition.broadcast()
    }
}
