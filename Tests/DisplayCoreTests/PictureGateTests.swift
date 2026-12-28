import Foundation
import Testing
@testable import DisplayCore

/// Each test plays out one way private content could end up on the monitor.
@Suite struct PictureGateTests {
    final class Monitor: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [Bool] = []
        /// Signalled once per whole picture the dongle has drawn.
        let drawn = DispatchSemaphore(value: 0)
        /// Signalled when something starts waiting for a picture.
        let waiting = DispatchSemaphore(value: 0)
        var pictureFails = false
        var offFailures = 0
        var onSubmit: (Bool) -> Void = { _ in }
        private var required = 0

        var history: [Bool] { lock.withLock { states } }
        var requirements: Int { lock.withLock { required } }
        func require() { lock.withLock { required += 1 } }
        func set(_ on: Bool) throws {
            onSubmit(on)
            try lock.withLock {
                if !on, offFailures > 0 {
                    offFailures -= 1
                    throw CocoaError(.fileWriteUnknown)
                }
                states.append(on)
            }
        }
    }

    let monitor = Monitor()
    let failures = Counter()
    var gate: PictureGate {
        PictureGate(monitor: .init(submit: monitor.set, confirm: {}, requirePicture: monitor.require, waitForPicture: { [monitor] in
            monitor.waiting.signal()
            monitor.drawn.wait()
            if monitor.pictureFails { throw CocoaError(.fileReadUnknown) }
        })) { [failures] _ in failures.add() }
    }

    /// Runs light() on its own thread and returns once it is waiting.
    func startLighting(_ gate: PictureGate) -> () -> Result<Bool, Error>? {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<Bool, Error>?
        Thread.detachNewThread {
            result = Result { try gate.light() }
            done.signal()
        }
        monitor.waiting.wait()
        return { done.wait(timeout: .now() + 2) == .success ? result : nil }
    }

    @Test func lightsOnlyAfterTheWholePictureIsDrawn() throws {
        let gate = gate
        #expect(try gate.light() == false, "nothing is allowed yet")
        gate.allow()
        let finish = startLighting(gate)
        #expect(monitor.history.isEmpty)
        monitor.drawn.signal()
        #expect(try finish()?.get() == true)
        #expect(monitor.history == [true])
    }

    @Test func lockingDuringTheWaitKeepsItDark() throws {
        let gate = gate
        gate.allow()
        let finish = startLighting(gate)
        gate.forbid()
        monitor.drawn.signal()
        #expect(try finish()?.get() == false)
        #expect(monitor.history == [false])
    }

    /// The display blanks and returns while the first picture is still on its way.
    @Test func aPictureFromBeforeABlankDoesNotCount() throws {
        let gate = gate
        gate.allow()
        let first = startLighting(gate)
        gate.setHidden(true)
        gate.setHidden(false)
        let second = startLighting(gate)
        monitor.drawn.signal()
        monitor.drawn.signal()
        let results = try [first()?.get(), second()?.get()]
        #expect(results == [false, true])
        #expect(monitor.history == [false, true], "off for the blank, then on once for the new picture")
    }

    /// A light() left over from before a pause may start after the next allow().
    @Test func everyPermissionAndReturnAsksForANewPicture() {
        let gate = gate
        gate.allow()
        #expect(monitor.requirements == 1)
        gate.setHidden(true)
        #expect(monitor.requirements == 1)
        gate.setHidden(false)
        #expect(monitor.requirements == 2)
    }

    /// Locking while the switch-on command is being queued must turn it off last.
    @Test func lockingDuringTheSwitchOnEndsDark() throws {
        let gate = gate
        gate.allow()
        let locked = DispatchSemaphore(value: 0)
        monitor.onSubmit = { on in
            guard on else { return }
            Thread.detachNewThread {
                gate.forbid()
                locked.signal()
            }
            usleep(20_000)
        }
        let finish = startLighting(gate)
        monitor.drawn.signal()
        _ = try finish()?.get()
        locked.wait()
        try gate.forbidAndConfirm()
        #expect(monitor.history == [true, false, false])
    }

    @Test func aFailedWaitOnlyMattersIfStillWanted() throws {
        monitor.pictureFails = true
        let gate = gate
        gate.allow()
        let cancelled = startLighting(gate)
        gate.forbid()
        monitor.drawn.signal()
        #expect(try cancelled()?.get() == false)
        gate.allow()
        let wanted = startLighting(gate)
        monitor.drawn.signal()
        #expect(throws: CocoaError.self) { try wanted()?.get() }
    }

    @Test func confirmingOffSurvivesOneLostReplyButNotTwo() throws {
        let gate = gate
        monitor.offFailures = 1
        try gate.forbidAndConfirm()
        #expect(monitor.history == [false])
        monitor.offFailures = 2
        #expect(throws: CocoaError.self) { try gate.forbidAndConfirm() }
    }
}
