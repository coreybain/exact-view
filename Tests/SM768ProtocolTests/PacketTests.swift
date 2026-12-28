import Testing
@testable import SM768Protocol

@Suite struct PacketTests {
    @Test func controlPacketMatchesVendorLayout() {
        let packet = Packet.heartbeats(resetIfUnread: true)
        #expect(packet.count == 0x2C)
        #expect(Array(packet[0..<12]) == Array("smifalconsta".utf8))
        #expect(packet.u32(at: 0x0C) == 0x2C)
        #expect(packet.u32(at: 0x10) == 6)
        #expect(Array(packet[0x14..<0x18]) == [0xD7, 3, 1, 0], "mask 3 covers both watchdogs")
    }

    @Test func secondViewSetsBit28() {
        #expect(Packet.hostPower(on: true, view: .second).u32(at: 0x10) == 0x1000_0006)
    }

    @Test func queriesUseTheLongerSize() {
        #expect(Packet.edidRequest(.hdmi).count == 0x30)
        #expect(Packet.edidRequest(.hdmi)[0x15] == 4)
    }

    @Test func setModePacksTenBytesPerView() {
        let mode = DisplayMode(width: 1920, height: 1080, refreshRate: 60)
        let packet = Packet.setMode(first: (.hdmi, mode))
        #expect(Array(packet[0x15..<0x1F]) == [0, 4, 2, 0x80, 0x07, 0x38, 0x04, 32, 60, 0])
        #expect(packet[0x1F] == 0xFF, "an unused view has source id -1")
    }

    @Test func rawHeaderPutsRowsBeforeColumns() {
        let rect = PixelRect(x: 64, y: 32, width: 128, height: 16)
        let header = Packet.rawFrameHeader(rect: rect, frameIndex: 7, view: .first)
        #expect(header.count % 16 == 0, "the copy engine needs an aligned source")
        #expect(header.u32(at: 0x0C) == UInt32(0x50 + 128 * 16 * 4))
        #expect(header.u32(at: 0x10) == 0x8000_0004, "plane 4 makes the RGB plane visible")
        #expect(Packet.rawFrameHeader(rect: rect, frameIndex: 7, view: .first, hidden: true).u32(at: 0x10) == 0x2000_0004, "plane 1 leaves the video plane in front")
        #expect(header.u32(at: 0x16) == 7)
        #expect((0..<6).map { header.u32(at: 0x30 + $0 * 4) } == [0, 32, 64, 16, 128, 128 * 16 * 4])
    }

    @Test func videoHeaderDescribesThreePlanes() {
        let header = Packet.videoFrameHeader(width: 1920, height: 1080, frameIndex: 9, view: .first)
        #expect(header.count == 0x50)
        #expect(header.u32(at: 0x0C) == 0x50 + 3_110_400)
        #expect(header.u32(at: 0x10) == 0xA000_0004)
        #expect(header.u32(at: 0x16) == 9)
        #expect(header.u32(at: 0x1A) == 0x20 + 3_110_400)
        #expect((0..<8).map { header.u32(at: 0x30 + $0 * 4) } == [0x10, 0, 0, 1080, 1920, 2_073_600, 518_400, 518_400])
    }

    @Test func noFirmwareWriteCommandExists() {
        let dangerous: Set<UInt8> = [0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x46, 0x77]
        #expect(Command.allCases.allSatisfy { !dangerous.contains($0.rawValue) })
    }
}

@Suite struct ReplyTests {
    func reply(_ kind: UInt8, size: Int = 0x30, _ edit: (inout [UInt8]) -> Void = { _ in }) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.replaceSubrange(0..<12, with: Packet.magic)
        bytes[0x10] = kind
        edit(&bytes)
        return bytes
    }

    @Test func parsesModeList() {
        let bytes = reply(0x64, size: 0x50) {
            $0.put(UInt16(2), at: 0x12)
            for (index, value) in [1920, 1080, 60, 32, 1280, 720, 50, 32].enumerated() {
                $0.put(UInt32(value), at: 0x30 + index * 4)
            }
        }
        #expect(Reply(bytes) == .modeList([
            DisplayMode(width: 1920, height: 1080, refreshRate: 60),
            DisplayMode(width: 1280, height: 720, refreshRate: 50),
        ]))
    }

    @Test func modeListCountCannotReadPastTheBuffer() {
        let bytes = reply(0x64) { $0.put(UInt16(500), at: 0x12) }
        #expect(Reply(bytes) == .modeList([]))
    }

    @Test func parsesFrameDoneAndHotplug() {
        #expect(Reply(reply(0xE9) { $0[0x11] = 3; $0.put(UInt32(42), at: 0x14) }) == .frameDone(source: 3, frameIndex: 42))
        #expect(Reply(reply(0xE1) { $0[0x11] = 4 }) == .monitorsChanged(.hdmi))
    }

    @Test func heartbeatReplyFailsUnlessBothTimersChanged() {
        func status(_ error: UInt8, _ changed: UInt8) -> Reply? {
            Reply(reply(0xD7) { $0[0x12] = error; $0[0x13] = changed })
        }
        #expect(status(0, 3) == .acknowledged(command: 0xD7, status: 0))
        #expect(status(0, 1) == .acknowledged(command: 0xD7, status: 1))
        #expect(status(1, 3) == .acknowledged(command: 0xD7, status: 1))
    }

    @Test func rejectsForeignAndTruncatedData() {
        #expect(Reply([UInt8](repeating: 0, count: 64)) == nil)
        #expect(Reply(Packet.magic) == nil)
        #expect(Reply(reply(0x60) { $0.put(UInt32(256), at: 0x12) }) == .failed(command: 0x60, status: 0))
    }
}
