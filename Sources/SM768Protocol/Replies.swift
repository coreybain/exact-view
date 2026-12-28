import Foundation

/// A message the dongle sends on its interrupt endpoint.
public enum Reply: Equatable, Sendable {
    /// `frameDone` source for raw frames.
    public static let rawFrameSource: UInt8 = 3

    /// Result of a control command. `status` is 0 on success.
    case acknowledged(command: UInt8, status: UInt8)
    case edid(output: Output, data: [UInt8])
    case modeList([DisplayMode])
    case capabilities([UInt8])
    case version([UInt8])
    /// Which outputs have a monitor attached now.
    case monitorsChanged(Output)
    /// The dongle has finished with this frame. It also sends this for frames it
    /// throws away, so it doesn't prove that anything was drawn.
    case frameDone(source: UInt8, frameIndex: UInt32)
    case heartbeat
    case failed(command: UInt8, status: UInt8)
    case unknown(kind: UInt8, bytes: [UInt8])

    public init?(_ bytes: [UInt8]) {
        guard bytes.count >= 0x18, Array(bytes[0..<12]) == Packet.magic else { return nil }
        let kind = bytes[0x10]
        let status = bytes[0x11]
        switch kind {
        case Command.edid.rawValue:
            let size = Int(bytes.u32(at: 0x12))
            guard status == 0, (128...512).contains(size), bytes.count >= 0x30 + size else {
                self = .failed(command: kind, status: status)
                return
            }
            self = .edid(output: Output(rawValue: bytes[0x16]), data: Array(bytes[0x30..<0x30 + size]))
        case Command.modeList.rawValue:
            guard status == 0 else {
                self = .failed(command: kind, status: status)
                return
            }
            let count = min(Int(bytes.u16(at: 0x12)), (bytes.count - 0x30) / 16)
            self = .modeList((0..<max(count, 0)).map { index in
                let offset = 0x30 + index * 16
                return DisplayMode(
                    width: Int(bytes.u32(at: offset)),
                    height: Int(bytes.u32(at: offset + 4)),
                    refreshRate: Int(bytes.u32(at: offset + 8)),
                    bitsPerPixel: Int(bytes.u32(at: offset + 12))
                )
            })
        case Command.capabilities.rawValue:
            self = .capabilities(bytes)
        case Command.version.rawValue:
            self = .version(bytes)
        case 0x30...0x32, 0x40, 0x41:
            self = .acknowledged(command: kind, status: status)
        case Command.heartbeats.rawValue:
            // This one reports errors in the next byte, then the timers it changed.
            let changedBoth = bytes[0x13] & 0b11 == 0b11
            self = .acknowledged(command: kind, status: status | bytes[0x12] | (changedBoth ? 0 : 1))
        case 0xE1:
            self = .monitorsChanged(Output(rawValue: bytes[0x11]))
        case 0xE9:
            self = .frameDone(source: bytes[0x11], frameIndex: bytes.u32(at: 0x14))
        case 0xEC:
            self = .heartbeat
        default:
            self = .unknown(kind: kind, bytes: bytes)
        }
    }

    /// Whether this is the dongle's answer to `command`, successful or not.
    public func answers(_ command: Command) -> Bool {
        switch self {
        case .acknowledged(let kind, _), .failed(let kind, _): kind == command.rawValue
        case .edid: command == .edid
        case .modeList: command == .modeList
        case .capabilities: command == .capabilities
        case .version: command == .version
        case .monitorsChanged, .frameDone, .heartbeat, .unknown: false
        }
    }
}
