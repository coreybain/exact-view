import CoreVideo
import Foundation
import SM768Protocol
import SM768USB
import Testing
@testable import DisplayCore

/// Draws packets the way the firmware does, from the bytes alone.
final class FakeDongle: FrameSink, @unchecked Sendable {
    let width: Int
    private let lock = NSLock()
    private var screen: [UInt32]
    private var received: UInt32 = 0
    private var bytesWaiting = 0
    private var mostBytesWaiting = 0
    private var packetsWaiting = 0
    private var mostPacketsWaiting = 0
    private var video: (luma: [UInt8], chroma: [UInt8], arrived: Date)?
    private var videoCount = 0
    private var videoWaiting = 0
    private var mostVideoWaiting = 0
    private var videoIsInFront = false
    private var switches: [String] = []
    private let queue = DispatchQueue(label: "fake-dongle")
    var delay: TimeInterval = 0
    var failing = false

    init(width: Int, height: Int) {
        self.width = width
        screen = Array(repeating: 0xDEAD_BEEF, count: width * height)
    }

    /// The RGB plane, or nothing while the video plane covers it.
    var pixels: [UInt32] { lock.withLock { videoIsInFront ? [] : screen } }
    var coveredPixels: [UInt32] { lock.withLock { screen } }
    /// The newest video frame, while it shows.
    var videoFrame: (luma: [UInt8], chroma: [UInt8])? { lock.withLock { videoIsInFront ? video.map { ($0.luma, $0.chroma) } : nil } }
    var videoFrames: Int { lock.withLock { videoCount } }
    var mostVideoFrames: Int { lock.withLock { mostVideoWaiting } }
    /// Each change of plane, in order.
    var history: [String] { lock.withLock { switches } }
    var packetCount: UInt32 { lock.withLock { received } }
    var mostWaiting: Int { lock.withLock { mostBytesWaiting } }
    var mostPackets: Int { lock.withLock { mostPacketsWaiting } }

    func enqueue(_ data: NSMutableData, completion: @escaping @Sendable (Error?) -> Void) throws {
        lock.withLock {
            bytesWaiting += data.length
            mostBytesWaiting = max(mostBytesWaiting, bytesWaiting)
            packetsWaiting += 1
            if data.bytes.load(fromByteOffset: 0x10, as: UInt32.self) >> 29 == 5 { videoWaiting += 1 }
            mostVideoWaiting = max(mostVideoWaiting, videoWaiting)
            mostPacketsWaiting = max(mostPacketsWaiting, packetsWaiting)
        }
        queue.async { [self] in
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            if failing { return completion(CocoaError(.fileReadUnknown)) }
            func word(_ offset: Int) -> Int { Int(data.bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) }
            let (y, x, height, columns) = (word(0x34), word(0x38), word(0x3C), word(0x40))
            #expect(word(0x0C) == data.length, "the header must state the real packet length")
            #expect(data.length % 1024 != 0, "would need an empty packet to end the transfer")
            let plane = word(0x10) >> 29
            lock.withLock {
                if plane == 5 {
                    #expect(word(0x30) == 0x10)
                    let bytes = [UInt8](Data(bytes: data.bytes + 0x50, count: data.length - 0x50)), luma = columns * height
                    #expect(bytes.count == luma * 3 / 2)
                    video = (Array(bytes[..<luma]), Array(bytes[luma...]), Date())
                    videoCount += 1
                    videoWaiting -= 1
                } else {
                    for row in 0..<height {
                        for column in 0..<columns {
                            screen[(y + row) * width + x + column] = data.bytes.loadUnaligned(fromByteOffset: 0x50 + (row * columns + column) * 4, as: UInt32.self)
                        }
                    }
                    #expect(plane == (videoIsInFront ? plane : 4), "only a covered picture may be drawn out of sight")
                    if plane == 4, videoIsInFront {
                        videoIsInFront = false
                        switches.append("exact")
                        uncovered.append(screen)
                    }
                }
                #expect(word(0x16) == Int(received) + 1, "frames must arrive in order")
                received += 1
                bytesWaiting -= data.length
                packetsWaiting -= 1
            }
            completion(nil)
        }
    }

    /// The RGB plane at each moment it came back into view.
    private var uncovered: [[UInt32]] = []
    var uncoveredPictures: [[UInt32]] { lock.withLock { uncovered } }

    func showVideoPlane(width: Int, height: Int) throws {
        lock.withLock {
            // Before the next refresh, the plane still holds an old frame.
            #expect(video.map { Date().timeIntervalSince($0.arrived) >= 1.0 / 60 } ?? false, "an old frame would flash up")
            videoIsInFront = true
            switches.append("video")
        }
    }

    func waitForRawFrame(_ index: UInt32, timeout: TimeInterval) throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while packetCount < index {
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            usleep(100)
        }
    }
}

@Suite struct FrameSenderTests {
    let mode = DisplayMode(width: 640, height: 488, refreshRate: 60)

    func buffer(_ pixels: [UInt32]) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        // Row padding, as real captures have, catches stride mistakes.
        CVPixelBufferCreate(nil, mode.width, mode.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferBytesPerRowAlignmentKey: 4096] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let base = CVPixelBufferGetBaseAddress(buffer!)!, stride = CVPixelBufferGetBytesPerRow(buffer!)
        pixels.withUnsafeBytes { source in
            for y in 0..<mode.height { memcpy(base + y * stride, source.baseAddress! + y * mode.width * 4, mode.width * 4) }
        }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }

    func wait(_ what: Comment, until done: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !done(), Date() < deadline { usleep(1000) }
        #expect(done(), what)
    }

    /// Changes random areas faster than the dongle draws, so frames get skipped.
    @Test func monitorEndsUpIdenticalToTheSource() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        dongle.delay = 0.002
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        var pixels = (0..<mode.width * mode.height).map { UInt32($0) &* 2_654_435_761 }
        sender.submit(buffer(pixels), changed: nil)
        for _ in 0..<150 {
            var changed: [CGRect] = []
            for _ in 0..<Int.random(in: 1...4) {
                let x = Int.random(in: 0..<mode.width - 1), y = Int.random(in: 0..<mode.height - 1)
                let width = Int.random(in: 1...min(200, mode.width - x)), height = Int.random(in: 1...min(90, mode.height - y))
                for row in y..<y + height { for column in x..<x + width { pixels[row * mode.width + column] = .random(in: 0...UInt32.max) } }
                changed.append(CGRect(x: x, y: y, width: width, height: height))
            }
            sender.submit(buffer(pixels), changed: changed)
            usleep(500)
        }
        wait("every pixel matches") { dongle.pixels == pixels }
        sender.stop()
    }

    /// Whatever waits in the dongle shows up as lag.
    @Test func aSlowDongleNeverHasMuchWaiting() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        dongle.delay = 0.004
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        for value in 1...60 {
            sender.submit(buffer(Array(repeating: UInt32(value), count: mode.width * mode.height)), changed: nil)
            usleep(3000)
        }
        wait("the newest frame wins") { dongle.pixels.first == 60 }
        #expect(dongle.mostWaiting > FrameSender.maxBytesInFlight / 2, "the test must push hard enough to matter")
        #expect(dongle.mostWaiting <= FrameSender.maxBytesInFlight)
        sender.stop()
    }

    /// The dongle holds 9 replies. Filling that up makes it reset itself.
    @Test func manySmallChangesNeverFillTheReplyBuffer() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        var pixels = Array(repeating: UInt32(0), count: mode.width * mode.height)
        sender.submit(buffer(pixels), changed: nil)
        wait("first frame arrives") { dongle.pixels == pixels }
        dongle.delay = 0.001
        for value in 1...20 {
            // One pixel in every other row of tiles makes many separate packets.
            var changed: [CGRect] = []
            for y in stride(from: 0, to: mode.height, by: 32) {
                pixels[y * mode.width] = UInt32(value)
                changed.append(CGRect(x: 0, y: y, width: 1, height: 1))
            }
            sender.submit(buffer(pixels), changed: changed)
            usleep(20_000)
        }
        wait("every pixel matches") { dongle.pixels == pixels }
        #expect(dongle.packetCount > 100, "the test must send many packets to matter")
        #expect(dongle.mostPackets <= 4)
        sender.stop()
    }

    @Test func unchangedPixelsAreNotSentAgain() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        let pixels = Array(repeating: UInt32(0xFF12_3456), count: mode.width * mode.height)
        sender.submit(buffer(pixels), changed: nil)
        wait("first frame arrives") { dongle.pixels == pixels }
        let count = dongle.packetCount
        sender.submit(buffer(pixels), changed: nil) // macOS says "everything", but nothing differs.
        usleep(100_000)
        #expect(dongle.packetCount == count)
        sender.stop()
    }

    @Test func theFirstFrameIsSentWholeWhateverMacOSReports() throws {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        let pixels = (0..<mode.width * mode.height).map { UInt32($0) }
        sender.submit(buffer(pixels), changed: [CGRect(x: 0, y: 0, width: 8, height: 8)])
        try sender.waitForFullFrame(timeout: 5)
        #expect(dongle.pixels == pixels)
        sender.stop()
    }

    /// After a pause, an acknowledgement from before it must not count.
    @Test func afterAPauseOnlyANewWholeFrameCounts() throws {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        let old = Array(repeating: UInt32(1), count: mode.width * mode.height)
        let new = Array(repeating: UInt32(2), count: mode.width * mode.height)
        sender.submit(buffer(old), changed: nil)
        try sender.waitForFullFrame(timeout: 5)
        sender.requireFullFrame()
        #expect(throws: SessionError.self) { try sender.waitForFullFrame(timeout: 0.1) }
        sender.submit(buffer(new), changed: [])
        try sender.waitForFullFrame(timeout: 5)
        #expect(dongle.pixels == new)
        sender.stop()
    }

    /// A grey desktop with a lighter window on it, and a clock in the corner.
    func desktop(windowAt x: Int) -> [UInt32] {
        var pixels = (0..<mode.width * mode.height).map { index in 0xFF00_0000 | UInt32(40 + index / mode.width % 80) * 0x010101 }
        for y in 465..<480 { for column in 0..<40 { pixels[y * mode.width + column] = 0xFF00_0000 | UInt32(x % 250) * 0x010101 } }
        for y in 40..<440 { for column in x..<x + 300 { pixels[y * mode.width + column] = 0xFF00_0000 | UInt32(150 + (y + column) % 100) * 0x010101 } }
        return pixels
    }

    /// Hands over frames 1/60 s apart, or as told, the way macOS does.
    func play(_ frames: [[UInt32]], every interval: TimeInterval = 1.0 / 60, on sender: FrameSender, from start: TimeInterval = 100) {
        for (number, pixels) in frames.enumerated() {
            sender.submit(buffer(pixels), changed: nil, at: start + Double(number) * interval)
            Thread.sleep(forTimeInterval: interval)
        }
    }

    @Test func aDraggedWindowUsesTheVideoPlaneAndEndsExact() throws {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        for drag in 1...2 {
            let frames = (0..<30).map { desktop(windowAt: drag * 20 + $0 * 8) }
            play(frames, on: sender, from: Double(drag) * 100)
            let luma = frames.last!.map { UInt8(truncatingIfNeeded: $0) }
            wait("the video plane shows the last frame") { dongle.videoFrame?.luma == luma }
            #expect(dongle.videoFrame?.chroma.allSatisfy { $0 == 128 } == true, "greys stay exact")
            wait("exact pixels come back") { dongle.pixels == frames.last! }
            #expect(dongle.uncoveredPictures.last == frames.last!, "the picture must be whole when it comes into view")
        }
        #expect(dongle.history == ["video", "exact", "video", "exact"])
        #expect(dongle.videoFrames > 30)
        #expect(dongle.mostVideoFrames <= 2)
        #expect(dongle.mostPackets <= 4)
        sender.stop()
    }

    /// Nothing then differs from the exact picture, but it still has to come back.
    @Test func aWindowDraggedBackToItsStartEndsExact() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, on: sender)
        wait("the drag shows as video") { dongle.videoFrame != nil }
        let start = dongle.coveredPixels
        sender.submit(buffer(start), changed: nil, at: 100 + 20.0 / 60)
        wait("exact pixels come back") { dongle.pixels == start }
        sender.stop()
    }

    @Test func colouredFramesUseFullRangeColour() throws {
        let converter = try #require(VideoConverter(mode: mode))
        let packet = TransferBuffer(byteCapacity: VideoConverter.packetLength(mode))
        var pixels = Array(repeating: UInt32(0xFFFF_0000), count: mode.width * mode.height) // Red.
        try pixels.withUnsafeMutableBytes { try converter.write($0.baseAddress!, stride: mode.width * 4, frameIndex: 1, to: packet) }
        let size = mode.width * mode.height
        func byte(_ offset: Int) -> Int { Int(packet.bytes.load(fromByteOffset: 0x50 + offset, as: UInt8.self)) }
        #expect(abs(byte(0) - 76) <= 1)
        #expect(abs(byte(size) - 85) <= 1, "Cb comes second")
        #expect(byte(size * 5 / 4) >= 254, "Cr comes last")
    }

    /// A cursor or spinner must not hold back the exact picture.
    @Test func smallChangesAfterADragDoNotDelayTheExactPicture() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, on: sender)
        wait("the drag shows as video") { dongle.videoFrame != nil }
        var pixels = desktop(windowAt: 172)
        let spinner = (0..<40).map { step in
            pixels[0] = UInt32(step)
            return pixels
        }
        play(spinner, on: sender, from: 100 + 20.0 / 60)
        #expect(dongle.history == ["video", "exact"], "it must switch back while the spinner still turns")
        wait("every pixel matches") { dongle.pixels == pixels }
        sender.stop()
    }

    @Test func exactPixelsStayForEverythingButLastingMovement() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        // Switching between apps, and a 30 fps video that fills under half the screen.
        play((0..<6).map { Array(repeating: UInt32($0), count: mode.width * mode.height) }, every: 0.1, on: sender)
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, every: 1.0 / 30, on: sender, from: 200)
        // A small window dragged at full speed.
        var pixels = desktop(windowAt: 172)
        play((0..<20).map { step in
            for y in 0..<100 { for x in 0..<100 { pixels[y * mode.width + x] = UInt32(step * 1000 + x) } }
            // Once, the whole screen changes too.
            return step == 10 ? desktop(windowAt: 20) : pixels
        }, on: sender, from: 300)
        wait("every pixel matches") { dongle.pixels == pixels }
        #expect(dongle.videoFrames == 0)
        sender.stop()
    }

    /// The pointer adds frames of its own, which must not make a 30 fps video look
    /// like 60 fps movement.
    @Test func movingThePointerOverASlowVideoDoesNotKeepItSoft() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, on: sender)
        wait("the drag shows as video") { dongle.videoFrame != nil }
        var pixels: [UInt32] = []
        for number in 0..<60 {
            let isVideoFrame = number % 2 == 0
            if isVideoFrame { pixels = desktop(windowAt: 20 + number * 4) }
            pixels[number * 4] = 0xFFFF_FFFF
            let area = isVideoFrame ? CGRect(x: 0, y: 0, width: 640, height: 488) : CGRect(x: number * 4, y: 0, width: 8, height: 8)
            sender.submit(buffer(pixels), changed: [area], at: 100 + Double(20 + number) / 60)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        #expect(dongle.history == ["video", "exact"], "exact pixels must come back while the video still plays")
        wait("every pixel matches") { dongle.pixels == pixels }
        sender.stop()
    }

    @Test func changesInColourAloneCountAsMovement() throws {
        let converter = try #require(VideoConverter(mode: mode))
        // Both have a brightness of 59.
        let packets = try [UInt32(0xFF3B_3B3B), 0xFF64_3200].map { colour in
            var pixels = Array(repeating: colour, count: mode.width * mode.height)
            let packet = TransferBuffer(byteCapacity: VideoConverter.packetLength(mode))
            try pixels.withUnsafeMutableBytes { try converter.write($0.baseAddress!, stride: mode.width * 4, frameIndex: 1, to: packet) }
            return packet
        }
        #expect(memcmp(packets[0].bytes + 0x50, packets[1].bytes + 0x50, mode.width * mode.height) == 0, "the test needs equal brightness")
        var all = TileMap(width: mode.width, height: mode.height)
        all.insertAll()
        #expect(converter.changedTiles(in: all, packets[0], packets[1]) == all.total)
        #expect(converter.changedTiles(in: all, packets[0], packets[0]) == 0)
    }

    /// The screen may stay still afterwards, so nothing else would fix the picture.
    @Test func anUnreadableLastFrameDoesNotLeaveTheVideoPlaneUp() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let failures = Counter()
        let sender = FrameSender(sink: dongle, mode: mode) { _ in failures.add() }
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, on: sender)
        wait("the drag shows as video") { dongle.videoFrame != nil }
        var tooSmall: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &tooSmall)
        sender.submit(tooSmall!, changed: nil)
        wait("the session ends, and so starts again") { failures.value == 1 }
        sender.stop()
    }

    @Test func aReadableFrameAfterAnUnreadableOneCarriesOn() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        var tooSmall: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &tooSmall)
        sender.submit(tooSmall!, changed: nil)
        Thread.sleep(forTimeInterval: 0.03)
        let good = desktop(windowAt: 100)
        sender.submit(buffer(good), changed: [])
        wait("the whole good frame arrives") { dongle.pixels == good }
        sender.stop()
    }

    @Test func aPauseDuringADragStartsAgainWithAWholeExactPicture() throws {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        let sender = FrameSender(sink: dongle, mode: mode) { Issue.record("failed: \($0)") }
        play((0..<20).map { desktop(windowAt: 20 + $0 * 8) }, on: sender)
        sender.requireFullFrame()
        #expect(throws: SessionError.self) { try sender.waitForFullFrame(timeout: 0.3) }
        let new = desktop(windowAt: 300)
        sender.submit(buffer(new), changed: [])
        try sender.waitForFullFrame(timeout: 5)
        #expect(dongle.pixels == new)
        sender.stop()
    }

    @Test func sizesTheVideoPlaneMayNotSuitStayExact() {
        #expect(VideoConverter(mode: DisplayMode(width: 1920, height: 1080, refreshRate: 60)) != nil)
        #expect(VideoConverter(mode: DisplayMode(width: 1680, height: 1050, refreshRate: 60)) == nil)
        #expect(VideoConverter(mode: DisplayMode(width: 3840, height: 2160, refreshRate: 30)) == nil)
    }

    @Test func aFailedTransferIsReportedOnceEvenIfTheScreenThenStaysStill() {
        let dongle = FakeDongle(width: mode.width, height: mode.height)
        dongle.failing = true
        let failures = Counter()
        let sender = FrameSender(sink: dongle, mode: mode) { _ in failures.add() }
        sender.submit(buffer(Array(repeating: UInt32(1), count: mode.width * mode.height)), changed: nil)
        wait("failure reported") { failures.value == 1 }
        let begin = Date()
        sender.stop()
        #expect(Date().timeIntervalSince(begin) < 1)
        #expect(failures.value == 1)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}
