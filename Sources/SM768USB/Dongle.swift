import Foundation
import IOKit
import IOUSBHost
import SM768Protocol

public enum DongleError: Error, CustomStringConvertible {
    case notConnected
    case inUse(String)
    case missingEndpoint
    case timedOut(String)
    case refused(command: UInt8, status: UInt8)
    case usb(String)

    public var description: String {
        switch self {
        case .notConnected: "No SM768 dongle found (USB 090c:0768)."
        case .inUse(let owner): "The dongle is in use by \(owner). Quit it first."
        case .missingEndpoint: "The dongle's display interface has no usable endpoints."
        case .timedOut(let what): "Timed out waiting for \(what)."
        case .refused(let command, let status): String(format: "Command 0x%02x refused with status 0x%02x.", command, status)
        case .usb(let message): "USB error: \(message)"
        }
    }
}

/// Keeps the IOKit code. `localizedDescription` alone says "Unable to send IO"
/// for every cause.
func describe(_ error: Error) -> String {
    let error = error as NSError
    let reason = error.localizedFailureReason.map { ", \($0)" } ?? ""
    return String(format: "0x%08x ", UInt32(truncatingIfNeeded: error.code)) + error.localizedDescription + reason
}

/// Talks to the display interface of one SM768 dongle.
///
/// Only the vendor interface is opened, so the dongle's audio and HID
/// interfaces stay with macOS.
public final class Dongle: @unchecked Sendable {
    public static let vendorID = 0x090C
    public static let productID = 0x0768
    static let displayInterface = 4
    static let alternateSetting = 1

    private let interface: IOUSBHostInterface
    private let bulkOut: IOUSBHostPipe
    private let replies: ReplyReader
    /// Held while queueing a transfer, so close() can't destroy the interface
    /// under one.
    private let sendLock = NSLock()
    /// Transfers queued with enqueue() that have not finished.
    private let queued = DispatchGroup()

    /// Who holds the dongle now, such as "pid 8903, macOS InstantVie".
    public static func currentOwner() -> String? {
        guard let service = firstDevice() else { return nil }
        defer { IOObjectRelease(service) }
        return property(service, "UsbExclusiveOwner") as? String
    }

    private static func firstDevice() -> io_service_t? {
        firstService(IOServiceMatching("IOUSBHostDevice")) { service in
            property(service, "idVendor") as? Int == vendorID && property(service, "idProduct") as? Int == productID
        }
    }

    public init() throws {
        guard let service = Self.firstService(IOServiceMatching("IOUSBHostInterface"), where: { service in
            Self.property(service, "idVendor") as? Int == Self.vendorID
                && Self.property(service, "idProduct") as? Int == Self.productID
                && Self.property(service, "bInterfaceNumber") as? Int == Self.displayInterface
        }) else { throw DongleError.notConnected }
        defer { IOObjectRelease(service) }
        if let owner = Self.currentOwner() { throw DongleError.inUse(owner) }

        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
            try interface.selectAlternateSetting(Self.alternateSetting)
        } catch {
            throw DongleError.usb("opening the display interface failed: \(describe(error))")
        }

        var output: IOUSBHostPipe?
        var input: IOUSBHostPipe?
        for number in 1...15 {
            for address in [number, number | 0x80] {
                guard let pipe = try? interface.copyPipe(withAddress: address) else { continue }
                let type = pipe.descriptors.pointee.descriptor.bmAttributes & 0x03
                if type == 2, address & 0x80 == 0 { output = output ?? pipe }
                if type == 3, address & 0x80 != 0 { input = input ?? pipe }
            }
        }
        guard let output, let input else {
            interface.destroy()
            throw DongleError.missingEndpoint
        }
        do {
            // Selecting the alternate setting leaves the two ends out of step. Without
            // this, every transfer fails with kIOReturnNotResponding (0xe00002ed).
            try output.clearStall()
            try input.clearStall()
        } catch {
            interface.destroy()
            throw DongleError.usb("clearing the pipes failed: \(describe(error))")
        }
        bulkOut = output
        replies = ReplyReader(pipe: input)
        replies.start()
    }

    /// For the log when a session ends.
    public var healthSummary: String { replies.summary }

    deinit { close() }

    public func close() {
        guard replies.stop() else { return }
        try? bulkOut.__abort(with: .synchronous)
        // A transfer may have passed the open check just before it closed. Wait
        // for that call to return, then abort whatever it submitted.
        sendLock.lock()
        sendLock.unlock()
        try? bulkOut.__abort(with: .synchronous)
        _ = queued.wait(timeout: .now() + 2)
        sendLock.lock()
        defer { sendLock.unlock() }
        interface.destroy()
    }

    /// Turns every monitor off, then closes. If that fails, the dongle's own
    /// reset clears them a few seconds later.
    public func hangUp() {
        do {
            for output in [Output.hdmi, .displayPort, .dvi, .crt] {
                try perform(.monitorPower, Packet.monitorPower(on: false, output: output, view: .first), timeout: 1)
            }
            try perform(.heartbeats, Packet.heartbeats(resetIfUnread: false), timeout: 1)
        } catch {}
        close()
    }

    // MARK: Sending

    /// Queues a transfer and returns at once. Transfers go out in order. The
    /// buffer must not change until `completion`, which runs on the USB queue.
    public func enqueue(_ data: NSMutableData, completion: @escaping @Sendable (Error?) -> Void) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        try checkOpen()
        let expected = data.length
        queued.enter()
        do {
            try bulkOut.enqueueIORequest(with: data, completionTimeout: 5) { [queued] status, count in
                let failed = status != kIOReturnSuccess || count != expected
                completion(failed ? DongleError.usb(String(format: "transfer failed: 0x%08x, %d of %d bytes",
                                                          UInt32(bitPattern: status), count, expected)) : nil)
                queued.leave()
            }
        } catch {
            queued.leave()
            throw DongleError.usb("queueing \(expected) bytes failed: \(describe(error))")
        }
    }

    private func checkOpen() throws {
        guard !replies.isStopped else { throw DongleError.usb("the dongle is closed") }
    }

    /// Sends a command, waits for its answer, and throws if the dongle refused it.
    @discardableResult
    public func perform(_ command: Command, _ packet: [UInt8], timeout: TimeInterval = 5) throws -> Reply {
        try submit(command, packet)
        return try confirm(command, timeout: timeout)
    }

    /// Queues a command and returns at once. Follow it with confirm().
    public func submit(_ command: Command, _ packet: [UInt8]) throws {
        replies.discard { $0.answers(command) }
        let data = TransferBuffer(packet)
        try enqueue(data) { [replies] error in
            withExtendedLifetime(data) {}
            if let error { replies.fail(error) }
        }
    }

    /// Waits for the answer to submit(), and throws if the dongle refused it.
    @discardableResult
    public func confirm(_ command: Command, timeout: TimeInterval) throws -> Reply {
        let reply = try wait(for: String(format: "command 0x%02x", command.rawValue), timeout: timeout) { $0.answers(command) }
        switch reply {
        case .acknowledged(let command, let status) where status != 0: throw DongleError.refused(command: command, status: status)
        case .failed(let command, let status): throw DongleError.refused(command: command, status: status)
        default: return reply
        }
    }

    /// Wakes the dongle and starts frame numbering at 1. Returns the
    /// capabilities reply. The dongle then also reports its monitors.
    public func begin() throws -> [UInt8] {
        for view in [View.first, .second] { try perform(.hostPower, Packet.hostPower(on: true, view: view)) }
        // From here until hangUp(), a crash makes the dongle reset itself instead
        // of leaving the desktop on the monitor. This also turns off the second
        // watchdog, which InstantView uses and may leave running.
        try perform(.heartbeats, Packet.heartbeats(resetIfUnread: true))
        try submit(.resetFrameIndex, Packet.control(.resetFrameIndex))
        // Until it is asked for capabilities, the firmware can draw its own logo
        // and change the display mode under us.
        let reply = try perform(.capabilities, Packet.control(.capabilities))
        // The reset has no reply of its own, but it came before that one. Any
        // frame reported so far belongs to an earlier connection.
        replies.forgetRawFrames()
        guard case .capabilities(let bytes) = reply else { return [] }
        return bytes
    }

    /// Sets the monitor's mode, with the RGB plane in front.
    public func setMode(_ mode: DisplayMode, on output: Output) throws {
        try perform(.setMode, Packet.setMode(first: (output, mode)))
        // This has no reply. The next command's reply shows it has run.
        try submit(.resetFrameIndex, Packet.control(.resetFrameIndex))
        try perform(.overlayOff, Packet.control(.overlayOff))
    }

    /// Puts the video plane in front, at once. A frame only reaches that plane at
    /// the next refresh, so wait for one first or an old frame shows.
    public func showVideoPlane(width: Int, height: Int) throws {
        try perform(.overlayOn, Packet.overlayOn(width: width, height: height, view: .first))
    }

    // MARK: Receiving

    public func wait(for what: String, timeout: TimeInterval, where matches: (Reply) -> Bool) throws -> Reply {
        try replies.wait(for: what, timeout: timeout, where: matches)
    }

    /// Waits until the dongle has finished with raw frame `index` and all before it.
    public func waitForRawFrame(_ index: UInt32, timeout: TimeInterval) throws {
        try replies.waitForRawFrame(index, timeout: timeout)
    }

    /// Whether a dongle is on the bus. Opens nothing.
    public static func isConnected() -> Bool {
        guard let service = firstDevice() else { return false }
        IOObjectRelease(service)
        return true
    }

    // MARK: IORegistry

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func firstService(_ matching: CFMutableDictionary?, where matches: (io_service_t) -> Bool) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            if matches(service) { return service }
            IOObjectRelease(service)
        }
        return nil
    }
}
