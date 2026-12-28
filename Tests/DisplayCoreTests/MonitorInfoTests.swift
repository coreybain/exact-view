import CoreGraphics
import SM768Protocol
import Testing
@testable import DisplayCore

@Suite struct MonitorInfoTests {
    /// Same identity as the BenQ GC2870 the app was built with.
    var edid: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 128)
        bytes.replaceSubrange(0..<20, with: [0, 255, 255, 255, 255, 255, 255, 0, 0x09, 0xD1, 0xDD, 0x78, 0x45, 0x54, 0, 0, 0x26, 0x1A, 1, 3])
        bytes[21] = 62
        bytes[22] = 34
        // sRGB primaries, as EDID packs them.
        bytes.replaceSubrange(25..<35, with: [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54])
        bytes.replaceSubrange(72..<90, with: [0, 0, 0, 0xFC, 0] + Array("BenQ GC2870\n ".utf8))
        bytes[127] = 0 &- bytes[0..<127].reduce(0, &+)
        return bytes
    }

    @Test func readsIdentitySizeNameAndColour() throws {
        let info = try #require(MonitorInfo(edid: edid))
        #expect(info.name == "BenQ GC2870")
        #expect((info.vendorID, info.productID, info.serialNumber) == (0x09D1, 0x78DD, 0x5445))
        #expect(info.sizeInMillimeters == CGSize(width: 620, height: 340))
        #expect(abs(info.red.x - 0.640) < 0.002 && abs(info.red.y - 0.330) < 0.002)
        #expect(abs(info.green.x - 0.300) < 0.002 && abs(info.green.y - 0.600) < 0.002)
        #expect(abs(info.blue.x - 0.150) < 0.002 && abs(info.blue.y - 0.060) < 0.002)
        #expect(abs(info.white.x - 0.3127) < 0.002 && abs(info.white.y - 0.3290) < 0.002)
    }

    @Test func rejectsDamagedData() {
        var damaged = edid
        damaged[40] ^= 1
        #expect(MonitorInfo(edid: damaged) == nil)
        #expect(MonitorInfo(edid: []) == nil)
    }

    @Test func picksTheMonitorsPreferred32BitMode() {
        let modes = [
            DisplayMode(width: 1920, height: 1080, refreshRate: 60, bitsPerPixel: 16),
            DisplayMode(width: 1366, height: 768, refreshRate: 60),
            DisplayMode(width: 1920, height: 1080, refreshRate: 60),
            DisplayMode(width: 1280, height: 720, refreshRate: 60),
        ]
        #expect(DisplaySession.bestMode(modes) == modes[2])
        #expect(DisplaySession.bestMode([]) == nil)
    }
}
