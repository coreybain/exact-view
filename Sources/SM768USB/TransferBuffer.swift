import Foundation

/// Page-aligned memory whose length can change without copying or clearing.
///
/// IOUSBHost takes NSMutableData. The stock class copies in `bytesNoCopy` and
/// zero-fills when it grows, which would cost CPU on every frame.
///
/// Sendable because only one side uses it at a time: the sender until it is
/// queued, then USB until the completion runs.
public final class TransferBuffer: NSMutableData, @unchecked Sendable {
    private let storage: UnsafeMutableRawPointer
    public let capacity: Int
    private var used = 0

    public init(byteCapacity: Int) {
        capacity = byteCapacity
        storage = .allocate(byteCount: byteCapacity, alignment: Int(getpagesize()))
        super.init()
    }

    convenience init(_ packet: [UInt8]) {
        self.init(byteCapacity: packet.count)
        packet.withUnsafeBytes { mutableBytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        length = packet.count
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not supported") }
    deinit { storage.deallocate() }

    public override var bytes: UnsafeRawPointer { UnsafeRawPointer(storage) }
    public override var mutableBytes: UnsafeMutableRawPointer { storage }
    public override var length: Int {
        get { used }
        set {
            precondition((0...capacity).contains(newValue), "transfer buffer overrun")
            used = newValue
        }
    }
}
