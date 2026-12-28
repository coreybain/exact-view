import CoreGraphics
import CVirtualDisplay
import Foundation
import SM768Protocol

/// An extra screen that macOS treats like a real monitor. It disappears when
/// this object is released.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    var id: CGDirectDisplayID { display.displayID }

    init(monitor: MonitorInfo, mode: DisplayMode) throws {
        guard NSClassFromString("CGVirtualDisplay") != nil, NSClassFromString("CGVirtualDisplaySettings") != nil else {
            throw SessionError.virtualDisplay("this version of macOS has no virtual display support")
        }
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue(label: "instant-view.virtual-display")
        descriptor.name = monitor.name
        descriptor.vendorID = monitor.vendorID
        descriptor.productID = monitor.productID
        descriptor.serialNumber = monitor.serialNumber
        descriptor.sizeInMillimeters = monitor.sizeInMillimeters
        descriptor.maxPixelsWide = UInt32(mode.width)
        descriptor.maxPixelsHigh = UInt32(mode.height)
        descriptor.redPrimary = monitor.red
        descriptor.greenPrimary = monitor.green
        descriptor.bluePrimary = monitor.blue
        descriptor.whitePoint = monitor.white
        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            throw SessionError.virtualDisplay("macOS refused to create the display")
        }
        // One mode, at the monitor's own resolution. Any other size would be
        // scaled, and scaling is what softens text.
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(mode.width), height: UInt32(mode.height), refreshRate: Double(mode.refreshRate))]
        guard display.apply(settings) else { throw SessionError.virtualDisplay("macOS refused the display mode") }
        self.display = display
    }
}
