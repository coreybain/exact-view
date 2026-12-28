import Foundation

/// Control commands this project is allowed to send.
///
/// The firmware also accepts commands that rewrite its flash, bootloader and
/// registers (0x06, 0x07, 0x08 and others). They are left out on purpose, so no
/// code path here can damage the dongle.
public enum Command: UInt8, CaseIterable, Sendable {
    case setMode = 0x30
    case monitorPower = 0x31
    case hostPower = 0x32
    case overlayOn = 0x40
    case overlayOff = 0x41
    case resetFrameIndex = 0x45
    case edid = 0x60
    case version = 0x61
    case modeList = 0x64
    case capabilities = 0x65
    case heartbeats = 0xD7
}

/// One of the two display pipelines inside the SM768.
public enum View: UInt32, Sendable {
    case first = 0
    case second = 1
}

/// Video outputs, as the bit mask the firmware uses.
public struct Output: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let dvi = Output(rawValue: 1)
    public static let crt = Output(rawValue: 2)
    public static let hdmi = Output(rawValue: 4)
    public static let displayPort = Output(rawValue: 8)
}

public struct DisplayMode: Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var refreshRate: Int
    public var bitsPerPixel: Int

    public init(width: Int, height: Int, refreshRate: Int, bitsPerPixel: Int = 32) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.bitsPerPixel = bitsPerPixel
    }
}

public struct PixelRect: Equatable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum Packet {
    public static let magic = Array("smifalconsta".utf8)
    /// Pixel data starts here in a raw frame packet. The copy engine silently
    /// ignores a source that is not 16-byte aligned, and 0x50 is.
    public static let rawPixelOffset = 0x50

    enum Kind: UInt32 {
        case raw = 4
        case control = 6
    }

    /// Plane numbers in the top three bits of the type word.
    enum Plane: UInt32 {
        /// Copies to the RGB plane and leaves the planes' visibility alone.
        case hiddenGraphics = 1
        /// Copies to the RGB plane, then turns it on and the video plane off.
        case graphics = 4
        /// The video plane. Whole frames take turns, so none shows half drawn.
        case video = 5
    }

    /// How set mode lays out the video plane. For 1080p InstantView picks tiles of
    /// 512 x 1024 bytes instead, and plain rows then come out scrambled.
    private static let plainRows: UInt8 = 2

    static func typeWord(_ kind: Kind, view: View, plane: Plane? = nil) -> UInt32 {
        (plane?.rawValue ?? 0) << 29 | view.rawValue << 28 | kind.rawValue
    }

    // MARK: Control

    public static func control(_ command: Command, view: View = .first, arguments: [UInt8] = []) -> [UInt8] {
        // Queries are 0x30 bytes in the vendor's driver, everything else 0x2c.
        let isQuery = (0x60...0x65).contains(command.rawValue)
        let size = isQuery ? 0x30 : 0x2C
        precondition(arguments.count <= size - 0x15, "control arguments do not fit")
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.replaceSubrange(0..<12, with: magic)
        bytes.put(UInt32(size), at: 0x0C)
        bytes.put(typeWord(.control, view: view), at: 0x10)
        bytes[0x14] = command.rawValue
        bytes.replaceSubrange(0x15..<0x15 + arguments.count, with: arguments)
        return bytes
    }

    public static func hostPower(on: Bool, view: View) -> [UInt8] {
        control(.hostPower, view: view, arguments: [on ? 1 : 0])
    }

    public static func monitorPower(on: Bool, output: Output, view: View) -> [UInt8] {
        // The firmware reads 0 as on.
        control(.monitorPower, view: view, arguments: [output.rawValue, on ? 0 : 1])
    }

    /// Sets the firmware's two watchdogs.
    ///
    /// With `resetIfUnread` on, the dongle resets itself, clearing the monitor,
    /// after we miss three of its heartbeat messages. The other watchdog expects
    /// regular packets from us and stays off.
    public static func heartbeats(resetIfUnread: Bool) -> [UInt8] {
        control(.heartbeats, arguments: [0b11, resetIfUnread ? 1 : 0, 0])
    }

    public static func edidRequest(_ output: Output) -> [UInt8] {
        control(.edid, arguments: [output.rawValue])
    }

    public static func modeListRequest(_ output: Output) -> [UInt8] {
        control(.modeList, arguments: [output.rawValue])
    }

    /// Sends the topology for both views. A nil view is switched off.
    ///
    /// Follow it with resetFrameIndex. That is when the firmware sets the video
    /// plane's row length.
    public static func setMode(first: (Output, DisplayMode)?, second: (Output, DisplayMode)? = nil) -> [UInt8] {
        var arguments: [UInt8] = []
        for (index, entry) in [first, second].enumerated() {
            guard let (output, mode) = entry else {
                arguments += [0xFF, 0, plainRows] + [UInt8](repeating: 0, count: 7)
                continue
            }
            arguments += [UInt8(index), output.rawValue, plainRows]
            arguments += UInt16(mode.width).littleEndianBytes
            arguments += UInt16(mode.height).littleEndianBytes
            arguments += [UInt8(mode.bitsPerPixel)]
            arguments += UInt16(mode.refreshRate).littleEndianBytes
        }
        return control(.setMode, arguments: arguments)
    }

    /// Shows the video plane, centred, in front of the RGB plane.
    public static func overlayOn(width: Int, height: Int, view: View) -> [UInt8] {
        control(.overlayOn, view: view, arguments: [1] + UInt16(width).littleEndianBytes + UInt16(height).littleEndianBytes)
    }

    // MARK: Pixels

    /// Header for one whole uncompressed 4:2:0 frame on the video plane.
    ///
    /// The caller appends all of Y, then Cb, then Cr, with no row padding.
    public static func videoFrameHeader(width: Int, height: Int, frameIndex: UInt32, view: View) -> [UInt8] {
        let luma = width * height
        precondition(width % 16 == 0 && luma % 64 == 0, "each colour plane must start on a 16-byte boundary")
        var bytes = rawFrameHeader(rect: PixelRect(x: 0, y: 0, width: width, height: height), frameIndex: frameIndex, view: view)
        bytes.put(UInt32(rawPixelOffset + luma * 3 / 2), at: 0x0C)
        bytes.put(typeWord(.raw, view: view, plane: .video), at: 0x10)
        bytes.put(UInt32(0x20 + luma * 3 / 2), at: 0x1A)
        bytes.put(UInt32(0x10), at: 0x30)
        for (offset, size) in [(0x44, luma), (0x48, luma / 4), (0x4C, luma / 4)] { bytes.put(UInt32(size), at: offset) }
        return bytes
    }

    /// Header for uncompressed 32-bit pixels, written straight to the RGB plane.
    ///
    /// The caller appends `width * height * 4` bytes of tightly packed pixels.
    /// The firmware works out the pixel depth from size, width and height.
    /// Unless `hidden`, it then shows the RGB plane instead of the video plane.
    public static func rawFrameHeader(rect: PixelRect, frameIndex: UInt32, view: View, hidden: Bool = false) -> [UInt8] {
        let pixelBytes = rect.width * rect.height * 4
        var bytes = [UInt8](repeating: 0, count: rawPixelOffset)
        bytes.replaceSubrange(0..<12, with: magic)
        bytes.put(UInt32(rawPixelOffset + pixelBytes), at: 0x0C)
        bytes.put(typeWord(.raw, view: view, plane: hidden ? .hiddenGraphics : .graphics), at: 0x10)
        bytes[0x14] = 4
        bytes[0x15] = 1
        bytes.put(frameIndex, at: 0x16)
        bytes.put(UInt32(0x20 + pixelBytes), at: 0x1A)
        bytes[0x1E] = 0x11 // Part 1 of 1.
        // Payload header. Note the order: y before x, height before width.
        bytes.put(UInt32(0), at: 0x30)
        bytes.put(UInt32(rect.y), at: 0x34)
        bytes.put(UInt32(rect.x), at: 0x38)
        bytes.put(UInt32(rect.height), at: 0x3C)
        bytes.put(UInt32(rect.width), at: 0x40)
        bytes.put(UInt32(pixelBytes), at: 0x44)
        return bytes
    }
}

extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian) { Array($0) } }
}

extension [UInt8] {
    mutating func put(_ value: some FixedWidthInteger, at offset: Int) {
        let bytes = value.littleEndianBytes
        replaceSubrange(offset..<offset + bytes.count, with: bytes)
    }

    func u16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func u32(at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(self[offset + $1]) << (8 * UInt32($1)) }
    }
}
