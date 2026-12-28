import CoreVideo
import Foundation
import SM768Protocol
import SM768USB

/// Where frames go. The dongle, or a stand-in for tests.
protocol FrameSink: AnyObject {
    func enqueue(_ data: NSMutableData, completion: @escaping @Sendable (Error?) -> Void) throws
    func waitForRawFrame(_ index: UInt32, timeout: TimeInterval) throws
    func showVideoPlane(width: Int, height: Int) throws
}

extension Dongle: FrameSink {}

/// Sends the newest picture to the dongle, on one of its two planes.
///
/// The RGB plane shows changed pixels exactly as captured. They are drawn over the
/// visible picture, though, and large areas take longer than a refresh, so a moving
/// window looks torn and falls behind. While something large keeps moving, the
/// video plane takes over. Its frames are small enough for 60 a second and each
/// replaces the last in one go, but colour has less detail. As soon as the movement
/// ends, the RGB plane is brought up to date out of sight and shown again.
///
/// If frames arrive faster than USB can carry them, their changes add up and
/// only the newest picture is sent.
final class FrameSender: @unchecked Sendable {
    /// 136 full rows at 1080p. Splitting larger areas lets the dongle draw one
    /// piece while USB carries the next.
    static let bufferSize = 1 << 20
    /// Data on its way to the screen at any moment. Everything queued here is lag:
    /// 4 MB is about 13 ms. Measured on the dongle, less than this slows it down
    /// and more doesn't speed it up.
    static let maxBytesInFlight = 4 << 20
    /// The dongle has room for only 9 replies, shared by frames, commands and its
    /// own heartbeat. If the heartbeat finds no room, it is never sent again and
    /// the dongle resets itself. InstantView allows 2 frames.
    static let maxPacketsInFlight = 4
    /// One arrives while the dongle copies the other. It has 3 places to put them.
    static let maxVideoFramesInFlight = 2
    /// How long the video plane stays after the last movement. Shorter would switch
    /// back and forth when a drag hesitates.
    static let settleDelay: TimeInterval = 0.15

    /// Transfer buffers of one size. Locked by `condition`.
    private final class Pool: @unchecked Sendable {
        /// Oldest first, so the last frame sent is the last one overwritten.
        var free: [TransferBuffer]
        init(count: Int, byteCapacity: Int) { free = (0..<count).map { _ in TransferBuffer(byteCapacity: byteCapacity) } }
    }

    private struct Work {
        var frame: CVPixelBuffer
        var changed: TileMap
        var isFull: Bool
        /// Average time between the large changes that led up to this frame.
        var interval: TimeInterval
    }

    /// What there is to know while the video plane is in front.
    private struct Movement {
        /// The newest frame, and the same as sent.
        var frame: CVPixelBuffer
        var video: TransferBuffer
        /// Everywhere the RGB plane may be out of date.
        var changed: TileMap
        var settleAt = Date(timeIntervalSinceNow: FrameSender.settleDelay)
    }

    private struct Pixels {
        let base: UnsafeMutableRawPointer
        let stride: Int
    }

    private let sink: FrameSink
    private let mode: DisplayMode
    private let converter: VideoConverter?
    private let onFailure: (Error) -> Void

    private let condition = NSCondition()
    private var latest: CVPixelBuffer?
    private var changed: TileMap
    /// Large changes handed over since the sending thread last took one, and when
    /// the newest came. The pointer's own frames would make a slow video look fast.
    private var largeChanges = 0
    private var largeChangeAt: TimeInterval = 0
    private var stopped = false
    private var finished = false
    private var failure: Error?
    /// Set at the start and after a pause. The next frame is then sent whole.
    private var needsFullFrame = true
    /// Last packet of the newest whole frame.
    private var fullFrameIndex: UInt32?
    private let pieces = Pool(count: FrameSender.maxPacketsInFlight, byteCapacity: FrameSender.bufferSize)
    /// A spare, so a new frame can be compared with the last one sent.
    private let videoFrames: Pool
    private var bytesSent = 0
    private var framesSent = 0
    private var videoFramesSent = 0

    // Only the sending thread touches these.
    /// What the RGB plane holds, shown or not.
    private let shadow: UnsafeMutableRawPointer
    private var frameIndex: UInt32 = 0
    private var inFlight: [(index: UInt32, bytes: Int)] = []
    private var lastLargeChangeAt: TimeInterval = 0
    /// Tries at the same unreadable frame.
    private var failedReads = 0
    private var detector = MovementDetector()
    private var movement: Movement?

    init(sink: FrameSink, mode: DisplayMode, onFailure: @escaping (Error) -> Void) {
        self.sink = sink
        self.mode = mode
        self.onFailure = onFailure
        converter = VideoConverter(mode: mode)
        videoFrames = Pool(count: converter == nil ? 0 : Self.maxVideoFramesInFlight + 1, byteCapacity: VideoConverter.packetLength(mode))
        changed = TileMap(width: mode.width, height: mode.height)
        shadow = .allocate(byteCount: mode.width * mode.height * 4, alignment: 16)
        let thread = Thread { [self] in run() }
        thread.name = "instant-view.sender"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit { shadow.deallocate() }

    /// Hands over a captured frame. Returns at once.
    func submit(_ frame: CVPixelBuffer, changed rects: [CGRect]?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        condition.lock()
        defer { condition.unlock() }
        guard !stopped else { return }
        var area = TileMap(width: mode.width, height: mode.height)
        if let rects { rects.forEach { area.insert($0) } } else { area.insertAll() }
        changed.formUnion(area)
        latest = frame
        if MovementDetector.isLarge(area.count, of: area.total) {
            largeChanges += 1
            largeChangeAt = time
        }
        condition.broadcast() // waitForFullFrame() may be waiting here too.
    }

    /// Forgets waiting frames and sends the next one whole.
    func requireFullFrame() {
        condition.lock()
        latest = nil
        needsFullFrame = true
        fullFrameIndex = nil
        condition.unlock()
    }

    /// Waits until the dongle has drawn a whole frame since requireFullFrame().
    func waitForFullFrame(timeout: TimeInterval) throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        while fullFrameIndex == nil, failure == nil, !stopped, condition.wait(until: deadline) {}
        let (index, failure) = (fullFrameIndex, failure)
        condition.unlock()
        if let failure { throw failure }
        guard let index else { throw SessionError.capture("no picture arrived") }
        try sink.waitForRawFrame(index, timeout: timeout)
    }

    /// Stops and waits for the sending thread to finish.
    func stop() {
        condition.lock()
        stopped = true
        latest = nil
        condition.broadcast()
        let deadline = Date(timeIntervalSinceNow: 3)
        while !finished, condition.wait(until: deadline) {}
        condition.unlock()
    }

    /// Frames and bytes sent since the last call, and how many went to the video plane.
    func takeStatistics() -> (frames: Int, video: Int, bytes: Int) {
        condition.lock()
        defer {
            (framesSent, videoFramesSent, bytesSent) = (0, 0, 0)
            condition.unlock()
        }
        return (framesSent, videoFramesSent, bytesSent)
    }

    // MARK: Sending thread

    private func run() {
        do {
            while let work = try takeWork() { try autoreleasepool { try send(work) } }
        } catch {
            condition.lock()
            let wasStopped = stopped
            if failure == nil { failure = error }
            condition.broadcast()
            condition.unlock()
            if !wasStopped { onFailure(error) }
        }
        movement = nil // Lets go of the captured frame.
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// Waits for a new frame. If none comes and a movement is over, hands back the
    /// last one, unchanged, so it can be shown exactly.
    private func takeWork() throws -> Work? {
        condition.lock()
        defer { condition.unlock() }
        // A failed transfer must end the session even if the screen never changes again.
        while latest == nil, failure == nil, !stopped {
            guard let movement, !needsFullFrame else { condition.wait(); continue }
            if !condition.wait(until: movement.settleAt), latest == nil, failure == nil, !stopped, !needsFullFrame {
                return Work(frame: movement.frame, changed: TileMap(width: mode.width, height: mode.height), isFull: false, interval: .infinity)
            }
        }
        guard !stopped else { return nil }
        if let failure { throw failure }
        guard let frame = latest else { return nil }
        let interval = largeChanges > 0 ? (largeChangeAt - lastLargeChangeAt) / Double(largeChanges) : .infinity
        let work = Work(frame: frame, changed: changed, isFull: needsFullFrame, interval: interval)
        latest = nil
        changed = TileMap(width: mode.width, height: mode.height)
        needsFullFrame = false
        (largeChanges, lastLargeChangeAt) = (0, largeChangeAt)
        return work
    }

    private func send(_ work: Work) throws {
        // A frame from before a mode change would read out of bounds.
        guard CVPixelBufferGetWidth(work.frame) >= mode.width, CVPixelBufferGetHeight(work.frame) >= mode.height,
              CVPixelBufferLockBaseAddress(work.frame, .readOnly) == kCVReturnSuccess else { return try retry(work) }
        defer { CVPixelBufferUnlockBaseAddress(work.frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(work.frame) else { return try retry(work) }
        failedReads = 0
        let pixels = Pixels(base: base, stride: CVPixelBufferGetBytesPerRow(work.frame))

        if work.isFull {
            var tiles = work.changed
            tiles.insertAll()
            try sendExact(tiles, pixels)
        } else if let movement, let converter {
            if Date() < movement.settleAt { try keepMoving(work, pixels, converter) } else { try settle(work, pixels) }
        } else {
            let tiles = outOfDate(work.changed, pixels)
            let isMoving = detector.note(changed: tiles.count, of: tiles.total, interval: work.interval)
            guard !tiles.isEmpty else { return }
            if isMoving, let converter { try startMoving(work.frame, tiles, pixels, converter) } else { try sendExact(tiles, pixels) }
        }
        condition.lock()
        framesSent += 1
        if movement != nil { videoFramesSent += 1 }
        if work.isFull, !needsFullFrame { fullFrameIndex = frameIndex }
        condition.broadcast()
        condition.unlock()
    }

    /// Puts an unreadable frame back, unless a newer one came. The screen may stay
    /// still from here on, so waiting for the next could leave an old picture up.
    private func retry(_ work: Work) throws {
        failedReads += 1
        guard failedReads < 20 else { throw SessionError.capture("a frame could not be read") }
        Thread.sleep(forTimeInterval: 0.01)
        condition.lock()
        defer { condition.unlock() }
        // requireFullFrame() was called meanwhile, so this picture is too old to show.
        guard !needsFullFrame, !stopped else { return }
        needsFullFrame = work.isFull
        changed.formUnion(work.changed)
        if latest == nil { latest = work.frame }
    }

    /// macOS reports changed areas generously. Keep only tiles where the RGB plane
    /// holds something else.
    private func outOfDate(_ candidates: TileMap, _ pixels: Pixels) -> TileMap {
        candidates.filter { tile in
            (tile.y..<tile.y + tile.height).contains { y in
                memcmp(pixels.base + y * pixels.stride + tile.x * 4, shadow + (y * mode.width + tile.x) * 4, tile.width * 4) != 0
            }
        }
    }

    // MARK: Video plane

    private func startMoving(_ frame: CVPixelBuffer, _ changed: TileMap, _ pixels: Pixels, _ converter: VideoConverter) throws {
        let video = try sendVideo(pixels, converter)
        // The frame reaches the plane at the refresh after it arrives. Until then the
        // plane still holds the end of the last movement.
        try sink.waitForRawFrame(frameIndex, timeout: 2)
        inFlight.removeAll()
        Thread.sleep(forTimeInterval: 1 / Double(mode.refreshRate))
        try sink.showVideoPlane(width: mode.width, height: mode.height)
        movement = Movement(frame: frame, video: video, changed: changed)
        detector = MovementDetector()
    }

    private func keepMoving(_ work: Work, _ pixels: Pixels, _ converter: VideoConverter) throws {
        guard let last = movement?.video else { return }
        let video = try sendVideo(pixels, converter)
        movement?.frame = work.frame
        movement?.video = video
        movement?.changed.formUnion(work.changed)
        // Small changes, such as a blinking cursor, must not hold back the exact picture.
        if MovementDetector.isMovement(changed: converter.changedTiles(in: work.changed, last, video), of: work.changed.total, interval: work.interval) {
            movement?.settleAt = Date(timeIntervalSinceNow: Self.settleDelay)
        }
    }

    /// Goes back to exact pixels.
    private func settle(_ work: Work, _ pixels: Pixels) throws {
        guard var changed = movement?.changed else { return }
        changed.formUnion(work.changed)
        var tiles = outOfDate(changed, pixels)
        // Something has to be sent, because its arrival is what switches planes.
        if tiles.isEmpty { tiles.insert(column: 0, row: 0) }
        try sendExact(tiles, pixels)
    }

    private func sendVideo(_ pixels: Pixels, _ converter: VideoConverter) throws -> TransferBuffer {
        let packet = try takeBuffer(from: videoFrames)
        try converter.write(pixels.base, stride: pixels.stride, frameIndex: nextFrameIndex(), to: packet)
        try enqueue(packet, from: videoFrames, maxPackets: Self.maxVideoFramesInFlight, maxBytes: .max)
        return packet
    }

    // MARK: RGB plane

    /// Draws `tiles` and ends any movement. The video plane then stays in front
    /// until the last piece, so nobody sees the picture being put together.
    private func sendExact(_ tiles: TileMap, _ pixels: Pixels) throws {
        let areas = tiles.rects().flatMap { rect in
            let rows = (Self.bufferSize - Packet.rawPixelOffset) / (rect.width * 4)
            return stride(from: 0, to: rect.height, by: rows).map {
                PixelRect(x: rect.x, y: rect.y + $0, width: rect.width, height: min(rows, rect.height - $0))
            }
        }
        for (number, area) in areas.enumerated() {
            try sendPiece(area, pixels, hidden: movement != nil && number < areas.count - 1)
        }
        movement = nil
    }

    private func sendPiece(_ rect: PixelRect, _ pixels: Pixels, hidden: Bool) throws {
        let packet = try takeBuffer(from: pieces)
        let header = Packet.rawFrameHeader(rect: rect, frameIndex: try nextFrameIndex(), view: .first, hidden: hidden)
        header.withUnsafeBytes { packet.mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let rowBytes = rect.width * 4
        var output = packet.mutableBytes + Packet.rawPixelOffset
        for y in rect.y..<rect.y + rect.height {
            let source = pixels.base + y * pixels.stride + rect.x * 4
            memcpy(output, source, rowBytes)
            memcpy(shadow + (y * mode.width + rect.x) * 4, source, rowBytes)
            output += rowBytes
        }
        packet.length = Packet.rawPixelOffset + rowBytes * rect.height
        try enqueue(packet, from: pieces, maxPackets: Self.maxPacketsInFlight, maxBytes: Self.maxBytesInFlight)
    }

    // MARK: Transfers

    /// The dongle ignores frames numbered below the last one, so start a new
    /// session instead of wrapping. That is weeks of constant movement away.
    private func nextFrameIndex() throws -> UInt32 {
        guard frameIndex < .max else { throw SessionError.capture("frame numbers ran out") }
        frameIndex += 1
        return frameIndex
    }

    /// Sends the packet numbered `frameIndex` once there is room for it.
    private func enqueue(_ packet: TransferBuffer, from pool: Pool, maxPackets: Int, maxBytes: Int) throws {
        let bytes = packet.length
        while let oldest = inFlight.first, inFlight.count >= maxPackets || inFlight.reduce(bytes, { $0 + $1.bytes }) > maxBytes {
            try sink.waitForRawFrame(oldest.index, timeout: 2)
            inFlight.removeFirst()
        }
        inFlight.append((frameIndex, bytes))
        try sink.enqueue(packet) { [self] error in
            condition.lock()
            pool.free.append(packet)
            bytesSent += bytes
            if failure == nil { failure = error }
            condition.broadcast()
            condition.unlock()
        }
    }

    private func takeBuffer(from pool: Pool) throws -> TransferBuffer {
        condition.lock()
        defer { condition.unlock() }
        while pool.free.isEmpty, failure == nil, !stopped { condition.wait() }
        if let failure { throw failure }
        guard !stopped, !pool.free.isEmpty else { throw CancellationError() }
        return pool.free.removeFirst()
    }
}
