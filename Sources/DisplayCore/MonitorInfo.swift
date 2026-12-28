import CoreGraphics
import Foundation

/// The parts of a monitor's EDID that macOS needs to recognise it.
///
/// Using the real values means macOS keeps the monitor's place in Display
/// Settings and matches colours to its actual primaries.
public struct MonitorInfo: Equatable, Sendable {
    public var name = "USB Display"
    public var vendorID: UInt32 = 0
    public var productID: UInt32 = 0
    public var serialNumber: UInt32 = 0
    public var sizeInMillimeters = CGSize(width: 600, height: 340)
    // sRGB, unless the EDID says otherwise.
    public var red = CGPoint(x: 0.640, y: 0.330)
    public var green = CGPoint(x: 0.300, y: 0.600)
    public var blue = CGPoint(x: 0.150, y: 0.060)
    public var white = CGPoint(x: 0.3127, y: 0.3290)

    public init?(edid: [UInt8]) {
        guard edid.count >= 128, Array(edid[0..<8]) == [0, 255, 255, 255, 255, 255, 255, 0],
              edid[0..<128].reduce(0, &+) == 0 else { return nil }
        vendorID = UInt32(edid[8]) << 8 | UInt32(edid[9])
        productID = UInt32(edid[10]) | UInt32(edid[11]) << 8
        serialNumber = (0..<4).reduce(0) { $0 | UInt32(edid[12 + $1]) << UInt32(8 * $1) }

        /// Each coordinate has 8 high bits in its own byte and 2 low bits shared.
        func point(_ high: Int, _ lowByte: Int, _ shift: Int) -> CGPoint {
            let low = Int(edid[lowByte]) >> shift
            return CGPoint(
                x: Double(Int(edid[high]) << 2 | (low >> 2 & 3)) / 1024,
                y: Double(Int(edid[high + 1]) << 2 | (low & 3)) / 1024
            )
        }
        let primaries = [point(27, 25, 4), point(29, 25, 0), point(31, 26, 4), point(33, 26, 0)]
        if primaries.allSatisfy({ $0.x > 0 && $0.y > 0 }) {
            (red, green, blue, white) = (primaries[0], primaries[1], primaries[2], primaries[3])
        }

        if edid[21] > 0, edid[22] > 0 { sizeInMillimeters = CGSize(width: Int(edid[21]) * 10, height: Int(edid[22]) * 10) }
        for block in stride(from: 54, to: 126, by: 18) {
            if edid[block] != 0 || edid[block + 1] != 0 {
                guard block == 54 else { continue }
                let width = Int(edid[block + 12]) | (Int(edid[block + 14]) & 0xF0) << 4
                let height = Int(edid[block + 13]) | (Int(edid[block + 14]) & 0x0F) << 8
                if width > 0, height > 0 { sizeInMillimeters = CGSize(width: width, height: height) }
            } else if edid[block + 3] == 0xFC {
                let text = edid[block + 5..<block + 18].prefix { $0 != 0x0A }
                let decoded = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if !decoded.isEmpty { name = decoded }
            }
        }
    }
}
