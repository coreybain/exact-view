// Hardware test tool. Answers what static analysis could not: does the dongle
// draw uncompressed pixels on its RGB plane, and how fast?
//
//   sm768-probe owner           who holds the dongle (opens nothing)
//   sm768-probe info            capabilities, EDID and mode list
//   sm768-probe raw [seconds]   show a lossless test chart
//   sm768-probe bench [seconds] full-screen raw throughput
//   sm768-probe stress [seconds] [packets in flight]
//                               many tiny frames, to see whether it resets itself
//   sm768-probe motion          a dragged window shown three ways, see Motion.swift

import Foundation
import SM768Protocol
import SM768USB

let mode = DisplayMode(width: 1920, height: 1080, refreshRate: 60)

func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// Pixels that make chroma loss, row/column mix-ups and misalignment obvious.
func chartPixel(_ x: Int, _ y: Int) -> UInt32 {
    let red: UInt32 = 0xFFFF_0000, green: UInt32 = 0xFF00_FF00, blue: UInt32 = 0xFF00_00FF
    let white: UInt32 = 0xFFFF_FFFF, black: UInt32 = 0xFF00_0000
    // One-pixel border. If any side is missing, the frame is shifted or cropped.
    if x == 0 || y == 0 || x == mode.width - 1 || y == mode.height - 1 { return red }
    // Asymmetric corner marker: green, wide and short, top left only.
    if x < 200, y < 40 { return green }
    switch y {
    case 100..<300: // One-pixel columns. 4:2:0 turns red/blue columns purple.
        if x < 640 { return x & 1 == 0 ? black : white }
        if x < 1280 { return x & 1 == 0 ? red : blue }
        return (x ^ y) & 1 == 0 ? red : green
    case 350..<550: // Smooth ramps. Banding means the plane is not 8 bits per channel.
        let level = UInt32(x * 255 / (mode.width - 1))
        switch (y - 350) / 50 {
        case 0: return black | level << 16
        case 1: return black | level << 8
        case 2: return black | level
        default: return black | level << 16 | level << 8 | level
        }
    case 600..<800:
        return [white, 0xFFFF_FF00, 0xFF00_FFFF, green, 0xFFFF_00FF, red, blue, black][min(x / 240, 7)]
    default:
        return 0xFF20_2020
    }
}

struct Tile {
    let rect: PixelRect
    let packet: NSMutableData
}

func makeTiles(width tileWidth: Int = mode.width, height tileHeight: Int = 270, pixel: (Int, Int) -> UInt32) -> [Tile] {
    var tiles: [Tile] = []
    for y in stride(from: 0, to: mode.height, by: tileHeight) {
        for x in stride(from: 0, to: mode.width, by: tileWidth) {
            let rect = PixelRect(x: x, y: y, width: min(tileWidth, mode.width - x), height: min(tileHeight, mode.height - y))
            let packet = TransferBuffer(byteCapacity: Packet.rawPixelOffset + rect.width * rect.height * 4)
            packet.length = packet.capacity
            let pixels = packet.mutableBytes.advanced(by: Packet.rawPixelOffset).assumingMemoryBound(to: UInt32.self)
            for row in 0..<rect.height {
                for column in 0..<rect.width {
                    pixels[row * rect.width + column] = pixel(x + column, y + row).littleEndian
                }
            }
            tiles.append(Tile(rect: rect, packet: packet))
        }
    }
    return tiles
}

/// Plane numbers for the type word. 4 also switches planes when it finishes, 1
/// only copies, and the firmware throws raw pixels for 3 away on arrival.
func send(_ tile: Tile, frameIndex: UInt32, plane: UInt32 = 4, to dongle: Dongle, done: (@Sendable () -> Void)? = nil) throws {
    let header = Packet.rawFrameHeader(rect: tile.rect, frameIndex: frameIndex, view: .first)
    header.withUnsafeBytes { tile.packet.mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    tile.packet.mutableBytes.storeBytes(of: (plane << 29 | 4).littleEndian, toByteOffset: 0x10, as: UInt32.self)
    try dongle.enqueue(tile.packet) { error in
        if let error { print("transfer: \(error)") }
        done?()
    }
}

func showGraphicsPlane(_ dongle: Dongle) throws {
    try dongle.setMode(mode, on: .hdmi)
    try dongle.perform(.monitorPower, Packet.monitorPower(on: true, output: .hdmi, view: .first))
}

/// Repeats full frames with a number of tiles in flight, then prints the speed.
func bench(_ tiles: [Tile], window: Int, plane: UInt32 = 4, seconds: Double, from start: UInt32, on dongle: Dongle) throws -> UInt32 {
    var index = start
    var frames = 0
    let begin = Date()
    while Date().timeIntervalSince(begin) < seconds {
        for tile in tiles {
            index += 1
            // A tile's buffer is reused each frame, so its last transfer must be done.
            let limit = UInt32(min(window, tiles.count))
            if index > start + limit { try dongle.waitForRawFrame(index - limit, timeout: 2) }
            try send(tile, frameIndex: index, plane: plane, to: dongle)
        }
        frames += 1
    }
    try dongle.waitForRawFrame(index, timeout: 2)
    let elapsed = Date().timeIntervalSince(begin)
    let bytes = tiles.reduce(0) { $0 + $1.packet.length } * frames
    print(String(format: "plane %d, %2d tiles, %2d in flight: %.1f fps, %.0f MB/s", plane, tiles.count, window, Double(frames) / elapsed, Double(bytes) / elapsed / 1e6))
    return index
}

/// Sends tiny frames with many replies wanted at once. The dongle has room for 9.
func stress(_ dongle: Dongle, seconds: Double, window: UInt32) {
    let tiles = makeTiles(width: 64, height: 16) { x, y in UInt32(0xFF00_0000) | UInt32(x * 7 + y * 13) }
    let begin = Date()
    var index: UInt32 = 0
    var missingReplies = 0
    do {
        while Date().timeIntervalSince(begin) < seconds {
            index += 1
            if index > window {
                do { try dongle.waitForRawFrame(index - window, timeout: 0.5) } catch DongleError.timedOut { missingReplies += 1 }
            }
            try send(tiles[Int(index) % tiles.count], frameIndex: index, to: dongle)
        }
        print("\(window) in flight: OK for \(Int(seconds)) s, \(index) frames, \(missingReplies) replies missing, \(dongle.healthSummary)")
    } catch {
        print(String(format: "%d in flight: RESET after %.1f s, %d frames, %d replies missing, ", window, Date().timeIntervalSince(begin), index, missingReplies)
            + "\(dongle.healthSummary) (\(error))")
    }
}

func run() throws {
    let command = CommandLine.arguments.dropFirst().first ?? "owner"
    let seconds = CommandLine.arguments.dropFirst(2).first.flatMap(Double.init) ?? 20
    if command == "owner" {
        print(Dongle.currentOwner() ?? "free, or not connected")
        return
    }
    guard ["info", "raw", "bench", "stress", "motion"].contains(command) else {
        print("usage: sm768-probe owner | info | raw [seconds] | bench [seconds] | stress [seconds] [packets] | motion")
        return
    }
    guard (1...600).contains(seconds) else {
        print("seconds must be from 1 to 600")
        return
    }

    let dongle = try Dongle()
    defer { dongle.hangUp() }
    let capabilities = try dongle.begin()

    if command == "info" {
        print("capabilities: \(hex(capabilities.dropFirst(0x30).prefix(32))) ...")
        print("monitors: \(try dongle.wait(for: "monitor report", timeout: 3) { if case .monitorsChanged = $0 { true } else { false } })")
        if case .edid(let output, let data) = try dongle.perform(.edid, Packet.edidRequest(.hdmi)) {
            print("EDID on output \(output.rawValue), \(data.count) bytes: \(hex(data.prefix(12))) ...")
        }
        if case .modeList(let modes) = try dongle.perform(.modeList, Packet.modeListRequest(.hdmi)) {
            for mode in modes { print("mode \(mode.width)x\(mode.height) \(mode.refreshRate) Hz \(mode.bitsPerPixel) bpp") }
        }
        return
    }

    try showGraphicsPlane(dongle)
    if command == "motion" { return try MotionTest(dongle).run() }
    if command == "stress" {
        return stress(dongle, seconds: seconds, window: UInt32(CommandLine.arguments.dropFirst(3).first ?? "") ?? 4)
    }
    let tiles = makeTiles(pixel: chartPixel)

    // One index per tile, so each acknowledgement belongs to exactly one transfer.
    var frameIndex: UInt32 = 0
    for tile in tiles {
        frameIndex += 1
        try send(tile, frameIndex: frameIndex, to: dongle)
    }
    try dongle.waitForRawFrame(frameIndex, timeout: 2)
    // It acknowledges frames it discards too. Only the monitor shows the truth.
    print("the dongle acknowledged the chart. Check the monitor.")

    if command == "raw" {
        print("holding for \(Int(seconds)) s")
        Thread.sleep(forTimeInterval: seconds)
        return
    }

    let share = max(seconds / 9, 1)
    // USB alone: these are discarded on arrival, so nothing waits for a copy.
    let slots = DispatchSemaphore(value: 4)
    var arrived = 0
    let begin = Date()
    while Date().timeIntervalSince(begin) < share {
        for tile in tiles {
            slots.wait()
            try send(tile, frameIndex: 1, plane: 3, to: dongle) { slots.signal() }
            arrived += tile.packet.length
        }
    }
    for _ in 0..<4 { slots.wait() }
    print(String(format: "USB alone: %.0f MB/s", Double(arrived) / Date().timeIntervalSince(begin) / 1e6))
    for _ in 0..<4 { slots.signal() }

    // The copy alone: time from the end of the transfer to the acknowledgement.
    let whole = makeTiles(height: mode.height, pixel: chartPixel)[0]
    var transfers: [Double] = [], copies: [Double] = []
    for _ in 0..<20 {
        frameIndex += 1
        let sent = DispatchSemaphore(value: 0)
        let start = Date()
        try send(whole, frameIndex: frameIndex, to: dongle) { sent.signal() }
        sent.wait()
        let transferred = Date()
        try dongle.waitForRawFrame(frameIndex, timeout: 2)
        transfers.append(transferred.timeIntervalSince(start) * 1000)
        copies.append(Date().timeIntervalSince(transferred) * 1000)
    }
    print(String(format: "whole frame: transfer %.1f ms, copy %.1f ms", transfers.sorted()[10], copies.sorted()[10]))

    for (height, window, plane) in [(1080, 2, 4), (270, 2, 4), (270, 4, 4), (270, 4, 1), (135, 4, 4), (135, 8, 4), (68, 16, 4)] as [(Int, Int, UInt32)] {
        frameIndex = try bench(makeTiles(height: height, pixel: chartPixel), window: window, plane: plane, seconds: share, from: frameIndex, on: dongle)
    }
    // Delay for a small change, such as one typed letter.
    let small = makeTiles(width: 64, height: 16, pixel: chartPixel)[0]
    var delays: [Double] = []
    for _ in 0..<200 {
        frameIndex += 1
        let begin = Date()
        try send(small, frameIndex: frameIndex, to: dongle)
        try dongle.waitForRawFrame(frameIndex, timeout: 2)
        delays.append(Date().timeIntervalSince(begin) * 1000)
    }
    delays.sort()
    print(String(format: "one 64x16 tile, sent and acknowledged: median %.2f ms, slowest 5%% over %.2f ms", delays[100], delays[190]))
}

setvbuf(stdout, nil, _IOLBF, 0)
do {
    try run()
} catch {
    FileHandle.standardError.write(Data("sm768-probe: \(error)\n".utf8))
    exit(1)
}
