import Testing
@testable import DisplayCore

@Suite struct StatsMeterTests {
    func totals(_ frames: Int, _ videoFrames: Int, _ bytes: Int) -> SentTotals {
        var totals = SentTotals()
        (totals.frames, totals.videoFrames, totals.bytes) = (frames, videoFrames, bytes)
        return totals
    }

    @Test func averagesCoverTheTimeBetweenReadings() throws {
        var meter = StatsMeter()
        #expect(meter.read(totals(1000, 10, 5_000_000), cpu: 4, at: 100) == nil)
        let movingReading = meter.read(totals(1120, 130, 377_000_000), cpu: 4.44, at: 102)
        let moving = try #require(movingReading)
        #expect((moving.framesPerSecond, moving.cpuPercent, moving.isMoving) == (60, 22, true))
        #expect(moving.megabytesPerSecond == 186)
        let stillReading = meter.read(totals(1120, 130, 377_000_000), cpu: 4.44, at: 103)
        let still = try #require(stillReading)
        #expect(still == Stats())
    }

    @Test func aNewSessionStartsFromZero() throws {
        var meter = StatsMeter()
        _ = meter.read(totals(1000, 500, 900_000_000), cpu: 0, at: 0)
        let statsReading = meter.read(totals(30, 0, 8_000_000), cpu: 0, at: 1)
        let stats = try #require(statsReading)
        #expect((stats.framesPerSecond, stats.megabytesPerSecond, stats.isMoving) == (30, 8, false))
    }
}
