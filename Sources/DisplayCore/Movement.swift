import Accelerate
import Foundation
import SM768Protocol
import SM768USB

/// Tells lasting movement, such as a window being dragged, from one-off changes.
///
/// Exact pixels are the better picture, so this asks for the video plane only
/// when large areas change again and again, faster than the eye can study them.
struct MovementDetector {
    private var streak = 0

    /// An eighth of the screen, 1 MB at 1080p. `changed` and `total` count tiles.
    static func isLarge(_ changed: Int, of total: Int) -> Bool { changed * 8 >= total }

    /// `interval` is the time between large changes.
    static func isMovement(changed: Int, of total: Int, interval: TimeInterval) -> Bool {
        // Nearly the whole screen, at any video frame rate. Or a large part of it,
        // at close to 60 frames a second. A 30 fps video in a window is neither, so
        // the text around it stays exact.
        changed * 4 >= total * 3 ? interval <= 0.06 : isLarge(changed, of: total) && interval <= 0.025
    }

    /// Notes one frame. True once movement has lasted a few frames.
    mutating func note(changed: Int, of total: Int, interval: TimeInterval) -> Bool {
        streak = Self.isMovement(changed: changed, of: total, interval: interval) ? streak + 1 : max(streak - 1, 0)
        return streak >= 3
    }
}

/// Makes the 4:2:0 frames the dongle's video plane shows.
///
/// Full-range BT.601, checked by eye on the dongle. Greys stay exact. Colour has
/// half the detail in each direction.
struct VideoConverter {
    private let mode: DisplayMode
    private var conversion = vImage_ARGBToYpCbCr()

    /// Nil for a mode whose frames might not suit the dongle.
    init?(mode: DisplayMode) {
        // Only 1080p has been tried, so don't go far past its frame size. The other
        // rules keep each row and colour plane on the boundaries the firmware uses,
        // and avoid a length where USB would need an extra empty packet.
        guard mode.width * mode.height <= 1920 * 1200, mode.width % 32 == 0, mode.height % 4 == 0,
              Self.packetLength(mode) % 1024 != 0 else { return nil }
        self.mode = mode
        var range = vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0)
        guard vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_601_4, &range, &conversion, kvImageARGB8888,
                                                            kvImage420Yp8_Cb8_Cr8, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
    }

    static func packetLength(_ mode: DisplayMode) -> Int { Packet.rawPixelOffset + mode.width * mode.height * 3 / 2 }

    /// Fills `packet` with one frame of BGRA `pixels`.
    func write(_ pixels: UnsafeMutableRawPointer, stride: Int, frameIndex: UInt32, to packet: TransferBuffer) throws {
        packet.length = Self.packetLength(mode)
        let header = Packet.videoFrameHeader(width: mode.width, height: mode.height, frameIndex: frameIndex, view: .first)
        header.withUnsafeBytes { packet.mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let (width, height) = (vImagePixelCount(mode.width), vImagePixelCount(mode.height)), size = mode.width * mode.height
        let luma = packet.mutableBytes + Packet.rawPixelOffset
        var source = vImage_Buffer(data: pixels, height: height, width: width, rowBytes: stride)
        var y = vImage_Buffer(data: luma, height: height, width: width, rowBytes: mode.width)
        var cb = vImage_Buffer(data: luma + size, height: height / 2, width: width / 2, rowBytes: mode.width / 2)
        var cr = vImage_Buffer(data: luma + size * 5 / 4, height: height / 2, width: width / 2, rowBytes: mode.width / 2)
        var conversion = conversion
        let result = vImageConvert_ARGB8888To420Yp8_Cb8_Cr8(&source, &y, &cb, &cr, &conversion, [3, 2, 1, 0], vImage_Flags(kvImageNoFlags))
        guard result == kvImageNoError else { throw SessionError.capture("converting a frame failed: \(result)") }
    }

    /// How many of `tiles` differ between two frames.
    func changedTiles(in tiles: TileMap, _ one: TransferBuffer, _ other: TransferBuffer) -> Int {
        let size = mode.width * mode.height
        func differs(_ rect: PixelRect, plane: Int, rowBytes: Int) -> Bool {
            let start = Packet.rawPixelOffset + plane + rect.x
            return (rect.y..<rect.y + rect.height).contains { memcmp(one.bytes + start + $0 * rowBytes, other.bytes + start + $0 * rowBytes, rect.width) != 0 }
        }
        return tiles.filter { tile in
            let half = PixelRect(x: tile.x / 2, y: tile.y / 2, width: tile.width / 2, height: tile.height / 2)
            return differs(tile, plane: 0, rowBytes: mode.width)
                || differs(half, plane: size, rowBytes: mode.width / 2)
                || differs(half, plane: size * 5 / 4, rowBytes: mode.width / 2)
        }.count
    }
}
