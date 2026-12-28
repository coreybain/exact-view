// A window dragged around a desktop, shown three ways, to judge by eye:
//   A  exact pixels, written over the visible picture as the app does now
//   B  whole frames on the video plane, swapped in one at a time
//   C  B while moving, exact pixels while still

import Accelerate
import AppKit
import SM768Protocol
import SM768USB

private let bytesPerRow = mode.width * 4

final class MotionTest {
    private let dongle: Dongle
    private var index: UInt32 = 0
    private var waiting: [UInt32] = []
    private var desktop: [UInt8]
    private let window: [UInt8]
    private let windowSize = (width: 1152, height: 720)
    private var screen: [UInt8]
    private var conversion = vImage_ARGBToYpCbCr()

    init(_ dongle: Dongle) {
        self.dongle = dongle
        desktop = Self.draw(mode.width, mode.height, Self.drawDesktop)
        window = Self.draw(windowSize.width, windowSize.height, Self.drawWindow)
        screen = desktop
        // Full range BT.601, the kind JPEG uses, which this plane was built for.
        var range = vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0)
        vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_601_4!, &range, &conversion, kvImageARGB8888, kvImage420Yp8_Cb8_Cr8, vImage_Flags(kvImageNoFlags))
    }

    func run() throws {
        label("A")
        compose(at: position(0))
        try sendExact(PixelRect(x: 0, y: 0, width: mode.width, height: mode.height))
        try stageA(seconds: 8)
        label("B")
        try stageB(seconds: 8)
        try settle()
        Thread.sleep(forTimeInterval: 1)
        label("C")
        for _ in 0..<5 {
            try stageB(seconds: 1.2)
            try settle()
            Thread.sleep(forTimeInterval: 1.2)
        }
    }

    // MARK: Stages

    private func stageA(seconds: Double) throws {
        let begin = Date()
        var frames = 0, previous = position(0)
        while Date().timeIntervalSince(begin) < seconds {
            let now = position(Date().timeIntervalSince(begin))
            compose(at: now)
            // The area the window left and the area it covers now, on the app's grid.
            let left = min(previous.x, now.x) / 64 * 64, top = min(previous.y, now.y) / 16 * 16
            let right = min((max(previous.x, now.x) + windowSize.width + 63) / 64 * 64, mode.width)
            let bottom = min((max(previous.y, now.y) + windowSize.height + 15) / 16 * 16, mode.height)
            try sendExact(PixelRect(x: left, y: top, width: right - left, height: bottom - top))
            previous = now
            frames += 1
        }
        print(String(format: "A  exact, as now: %.0f fps", Double(frames) / Date().timeIntervalSince(begin)))
    }

    private func stageB(seconds: Double) throws {
        let begin = Date()
        var frames = 0, converting = 0.0
        while Date().timeIntervalSince(begin) < seconds {
            compose(at: position(Double(frames) / 60))
            let start = Date()
            let packet = videoFrame()
            converting += Date().timeIntervalSince(start)
            try send(packet, inFlight: 2)
            if frames == 0 {
                // Turn the plane on only once it holds this frame, not an old one.
                try dongle.waitForRawFrame(index, timeout: 2)
                // It swaps the frame in at its next refresh.
                Thread.sleep(forTimeInterval: 1 / 60)
                try dongle.showVideoPlane(width: mode.width, height: mode.height)
            }
            frames += 1
            let next = begin.addingTimeInterval(Double(frames) / 60)
            if next > Date() { Thread.sleep(until: next) }
        }
        print(String(format: "B  video plane: %.0f fps, %.1f ms to convert each", Double(frames) / Date().timeIntervalSince(begin), converting / Double(frames) * 1000))
    }

    /// Redraws the hidden exact picture, then uncovers it with the last piece.
    private func settle() throws {
        try sendExact(PixelRect(x: 0, y: 0, width: mode.width, height: mode.height), hidden: true)
        try dongle.waitForRawFrame(index, timeout: 2)
    }

    // MARK: Sending

    private func send(_ packet: TransferBuffer, inFlight: Int) throws {
        waiting.append(index)
        if waiting.count > inFlight { try dongle.waitForRawFrame(waiting.removeFirst(), timeout: 2) }
        try dongle.enqueue(packet) { error in if let error { print("transfer: \(error)") } }
    }

    private func sendExact(_ rect: PixelRect, hidden: Bool = false) throws {
        let rows = (1 << 20) / (rect.width * 4)
        for top in stride(from: 0, to: rect.height, by: rows) {
            let piece = PixelRect(x: rect.x, y: rect.y + top, width: rect.width, height: min(rows, rect.height - top))
            index += 1
            let packet = TransferBuffer(byteCapacity: Packet.rawPixelOffset + piece.width * piece.height * 4)
            packet.length = packet.capacity
            let header = Packet.rawFrameHeader(rect: piece, frameIndex: index, view: .first, hidden: hidden && top + rows < rect.height)
            header.withUnsafeBytes { packet.mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            screen.withUnsafeBytes { source in
                for y in 0..<piece.height {
                    memcpy(packet.mutableBytes + Packet.rawPixelOffset + y * piece.width * 4, source.baseAddress! + (piece.y + y) * bytesPerRow + piece.x * 4, piece.width * 4)
                }
            }
            try send(packet, inFlight: 4)
        }
    }

    private func videoFrame() -> TransferBuffer {
        index += 1
        let header = Packet.videoFrameHeader(width: mode.width, height: mode.height, frameIndex: index, view: .first)
        let packet = TransferBuffer(byteCapacity: Packet.rawPixelOffset + mode.width * mode.height * 3 / 2)
        packet.length = packet.capacity
        header.withUnsafeBytes { packet.mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        convert(to: packet.mutableBytes + Packet.rawPixelOffset)
        return packet
    }

    /// Writes Y, then Cb, then Cr, as plain rows.
    private func convert(to luma: UnsafeMutableRawPointer) {
        let size = mode.width * mode.height
        let (w, h) = (vImagePixelCount(mode.width), vImagePixelCount(mode.height))
        var y = vImage_Buffer(data: luma, height: h, width: w, rowBytes: mode.width)
        var cb = vImage_Buffer(data: luma + size, height: h / 2, width: w / 2, rowBytes: mode.width / 2)
        var cr = vImage_Buffer(data: luma + size * 5 / 4, height: h / 2, width: w / 2, rowBytes: mode.width / 2)
        screen.withUnsafeMutableBytes { pixels in
            var source = vImage_Buffer(data: pixels.baseAddress!, height: h, width: w, rowBytes: bytesPerRow)
            _ = vImageConvert_ARGB8888To420Yp8_Cb8_Cr8(&source, &y, &cb, &cr, &conversion, [3, 2, 1, 0], vImage_Flags(kvImageNoFlags))
        }
    }

    // MARK: Drawing

    /// A brisk drag in a loop.
    private func position(_ time: Double) -> (x: Int, y: Int) {
        (Int(384 + 370 * sin(time * 2.6)), Int(180 + 160 * sin(time * 1.7)))
    }

    private func compose(at position: (x: Int, y: Int)) {
        screen = desktop
        for y in 0..<windowSize.height {
            let row = y * windowSize.width * 4
            screen.replaceSubrange((position.y + y) * bytesPerRow + position.x * 4..<(position.y + y) * bytesPerRow + (position.x + windowSize.width) * 4,
                                   with: window[row..<row + windowSize.width * 4])
        }
    }

    private func label(_ text: String) {
        desktop = Self.draw(mode.width, mode.height) { size in
            Self.drawDesktop(size)
            NSString(string: text).draw(at: NSPoint(x: 24, y: size.height - 150), withAttributes: [.font: NSFont.systemFont(ofSize: 120, weight: .bold), .foregroundColor: NSColor.white])
        }
        if text == "A" { screen = desktop }
    }

    private static func draw(_ width: Int, _ height: Int, _ body: (NSSize) -> Void) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            body(NSSize(width: width, height: height))
            NSGraphicsContext.current = nil
        }
        return pixels
    }

    private static func drawDesktop(_ size: NSSize) {
        NSGradient(colors: [NSColor(red: 0.85, green: 0.5, blue: 0.3, alpha: 1), NSColor(red: 0.2, green: 0.3, blue: 0.5, alpha: 1)])!.draw(in: NSRect(origin: .zero, size: size), angle: 70)
        // Still text, in the colours most likely to soften.
        for (row, color) in [NSColor.red, .blue, .green, .white, .black].enumerated() {
            NSString(string: "Still text. Does this change when the window starts or stops moving? 0123456789")
                .draw(at: NSPoint(x: 180, y: size.height - 40 - CGFloat(row) * 20), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: color])
        }
    }

    private static func drawWindow(_ size: NSSize) {
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(white: 0.9, alpha: 1).setFill()
        NSRect(x: 0, y: size.height - 38, width: size.width, height: 38).fill()
        for (x, color) in [(16, NSColor.systemRed), (38, .systemYellow), (60, .systemGreen)] as [(CGFloat, NSColor)] {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: size.height - 26, width: 13, height: 13)).fill()
        }
        let colors: [NSColor] = [.black, .black, .systemBlue, .black, .systemRed, .darkGray]
        for row in 0..<36 {
            NSString(string: "\(row + 1).  The quick brown fox jumps over the lazy dog while this window is dragged around the screen, 0123456789.")
                .draw(at: NSPoint(x: 24, y: size.height - 62 - CGFloat(row) * 18), withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: colors[row % colors.count]])
        }
    }
}
