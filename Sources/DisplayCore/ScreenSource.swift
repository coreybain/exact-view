import CDisplayStream
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import SM768Protocol

/// Captures one display and reports what changed in each frame.
///
/// CGDisplayStream comes first, because it shows every window a real monitor
/// would. ScreenCaptureKit is the fallback if macOS no longer has it.
final class ScreenSource {
    private let output: CaptureOutput
    private var capture: Capture?

    init(onFrame: @escaping CaptureOutput.FrameHandler, onHidden: @escaping (Bool) -> Void, onFailure: @escaping (Error) -> Void) {
        output = CaptureOutput(onFrame: onFrame, onHidden: onHidden, onFailure: onFailure)
    }

    func start(display id: CGDirectDisplayID, mode: DisplayMode) async throws {
        // A new virtual display takes a moment to become ready.
        for _ in 0..<30 where IVDisplayStream.isAvailable {
            // A mirrored display never counts as active.
            if CGDisplayIsActive(id) != 0 || CGDisplayIsInMirrorSet(id) != 0, let stream = DisplayStreamCapture(display: id, mode: mode, output: output), stream.start() {
                capture = stream
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let kit = ScreenCaptureKitCapture(output: output)
        capture = kit
        try await kit.start(display: id, mode: mode)
    }

    /// False on the fallback, which can't show windows marked private.
    var showsEveryWindow: Bool { capture is DisplayStreamCapture }

    /// Nothing is reported after this returns.
    func stop() async {
        output.close()
        await capture?.stop()
        capture = nil
    }
}

private protocol Capture {
    func stop() async
}

/// Passes on what a capture reports, until it is closed.
final class CaptureOutput {
    /// Changed areas in pixels. Nil means treat everything as changed.
    typealias FrameHandler = (CVPixelBuffer, [CGRect]?) -> Void

    let queue = DispatchQueue(label: "exact-view.capture", qos: .userInteractive)
    private let onFrame: FrameHandler
    /// Called with true when macOS blanks or suspends the display, and with
    /// false just before the first frame after that.
    private let onHidden: (Bool) -> Void
    private let onFailure: (Error) -> Void
    // Only used on `queue`.
    private var isHidden = false
    private var isClosed = false
    private var missedChanges = false

    init(onFrame: @escaping FrameHandler, onHidden: @escaping (Bool) -> Void, onFailure: @escaping (Error) -> Void) {
        self.onFrame = onFrame
        self.onHidden = onHidden
        self.onFailure = onFailure
    }

    func close() { queue.sync { isClosed = true } }

    // MARK: Call these on `queue`

    func frame(_ buffer: CVPixelBuffer, changed: [CGRect]?) {
        guard !isClosed else { return }
        setHidden(false)
        onFrame(buffer, missedChanges ? nil : changed)
        missedChanges = false
    }

    /// A frame came without a picture. What changed in it is unknown, so the next
    /// one counts as changed all over.
    func missedFrame() { missedChanges = true }

    func hidden() { setHidden(true) }

    func fail(_ error: Error) {
        guard !isClosed else { return }
        isClosed = true
        onFailure(error)
    }

    private func setHidden(_ hidden: Bool) {
        guard !isClosed, hidden != isHidden else { return }
        isHidden = hidden
        onHidden(hidden)
    }
}

private final class DisplayStreamCapture: Capture, @unchecked Sendable {
    /// macOS needs the stream kept until it reports .stopped, however long that
    /// takes. This holds it until then, even once nothing else does.
    private final class Keeper: @unchecked Sendable { var stream: IVDisplayStream? }

    private let stream: IVDisplayStream
    private let keeper = Keeper()
    private let ended = DispatchSemaphore(value: 0)

    init?(display: CGDirectDisplayID, mode: DisplayMode, output: CaptureOutput) {
        guard let stream = IVDisplayStream(display: display, width: mode.width, height: mode.height, queue: output.queue, handler: { [ended, keeper] status, buffer, rects in
            switch status {
            case .complete:
                if let buffer { output.frame(buffer, changed: rects?.map(\.rectValue)) } else { output.missedFrame() }
            case .idle: break
            case .blank: output.hidden()
            case .stopped:
                // Not here, or the stream would be freed inside its own callback.
                DispatchQueue.global().async { keeper.stream = nil }
                ended.signal()
                output.fail(SessionError.capture("macOS stopped the capture"))
            @unknown default: break
            }
        }) else { return nil }
        self.stream = stream
    }

    func start() -> Bool {
        keeper.stream = stream
        guard stream.start() else {
            keeper.stream = nil
            return false
        }
        return true
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                stream.stop()
                _ = ended.wait(timeout: .now() + 1)
                continuation.resume()
            }
        }
    }
}

private final class ScreenCaptureKitCapture: NSObject, Capture, SCStreamOutput, SCStreamDelegate {
    private let output: CaptureOutput
    private var stream: SCStream?

    init(output: CaptureOutput) { self.output = output }

    func start(display id: CGDirectDisplayID, mode: DisplayMode) async throws {
        let configuration = SCStreamConfiguration()
        configuration.width = mode.width
        configuration.height = mode.height
        // BGRA is what the dongle's RGB plane stores, so nothing is converted.
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = .zero // The display's own refresh rate.
        configuration.scalesToFit = false
        configuration.showsCursor = true
        configuration.queueDepth = 5
        let filter = SCContentFilter(display: try await Self.display(id), excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: output.queue)
        self.stream = stream
        try await stream.startCapture()
    }

    func stop() async { try? await stream?.stopCapture() }

    /// A new virtual display takes a moment to appear in the shareable list.
    private static func display(_ id: CGDirectDisplayID) async throws -> SCDisplay {
        for _ in 0..<30 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let display = content.displays.first(where: { $0.displayID == id }) { return display }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SessionError.capture("macOS did not offer the new display for capture")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) else { return }
        switch status {
        case .complete, .started:
            if let buffer = sample.imageBuffer { output.frame(buffer, changed: status == .started ? nil : Self.rects(info[.dirtyRects])) }
        case .blank, .suspended: output.hidden()
        case .stopped: output.fail(SessionError.capture("macOS stopped the capture"))
        case .idle: break
        @unknown default: break
        }
    }

    /// The header promises NSValue, but macOS has always sent dictionaries.
    private static func rects(_ value: Any?) -> [CGRect]? {
        guard let items = value as? [Any] else { return nil }
        var rects: [CGRect] = []
        for item in items {
            if CFGetTypeID(item as CFTypeRef) == CFDictionaryGetTypeID(), let rect = CGRect(dictionaryRepresentation: item as! CFDictionary) {
                rects.append(rect)
            } else if let rect = (item as? NSValue)?.rectValue {
                rects.append(rect)
            } else {
                return nil
            }
        }
        return rects
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { output.queue.async { [output] in output.fail(error) } }
}
