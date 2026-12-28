import Foundation

/// What the app was doing between two readings.
public struct Stats: Equatable, Sendable {
    public var framesPerSecond = 0
    public var megabytesPerSecond = 0.0
    /// Share of one CPU core.
    public var cpuPercent = 0
    /// Something large was moving, so frames had half the colour detail.
    public var isMoving = false

    public init() {}
}

public struct StatsMeter {
    private var last: (sent: SentTotals, cpu: TimeInterval, time: TimeInterval)?

    public init() {}

    /// Averages since the previous call. Nil the first time.
    public mutating func read(
        _ sent: SentTotals, cpu: TimeInterval = StatsMeter.cpuTime(), at time: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Stats? {
        defer { last = (sent, cpu, time) }
        guard let last else { return nil }
        // A new session counts from zero again.
        let before = sent.frames < last.sent.frames || sent.bytes < last.sent.bytes ? SentTotals() : last.sent
        let seconds = max(time - last.time, 0.1)
        var stats = Stats()
        stats.framesPerSecond = Int((Double(sent.frames - before.frames) / seconds).rounded())
        stats.megabytesPerSecond = Double(sent.bytes - before.bytes) / seconds / 1e6
        stats.cpuPercent = Int((100 * (cpu - last.cpu) / seconds).rounded())
        stats.isMoving = sent.videoFrames > before.videoFrames
        return stats
    }

    /// CPU time this app has used so far, in seconds.
    public static func cpuTime() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }
}
