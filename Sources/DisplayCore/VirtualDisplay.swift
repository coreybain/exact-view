import CoreGraphics
import CVirtualDisplay
import Foundation
import SM768Protocol

/// An extra screen that macOS treats like a real monitor. It disappears when
/// this object is released.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    var id: CGDirectDisplayID { display.displayID }

    /// With `hiDPI`, macOS draws everything at twice the size, as on a Retina
    /// screen. Each pixel it draws is still one pixel of the monitor.
    init(monitor: MonitorInfo, mode: DisplayMode, hiDPI: Bool = false) throws {
        guard NSClassFromString("CGVirtualDisplay") != nil, NSClassFromString("CGVirtualDisplaySettings") != nil else {
            throw SessionError.virtualDisplay("this version of macOS has no virtual display support")
        }
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue(label: "exact-view.virtual-display")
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
        // Only sizes that use the monitor's own pixels. Any other would be scaled,
        // and scaling is what softens text.
        let scale = hiDPI ? 2 : 1
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = hiDPI ? 1 : 0
        settings.modes = Set([1, scale]).map {
            CGVirtualDisplayMode(width: UInt32(mode.width / $0), height: UInt32(mode.height / $0), refreshRate: Double(mode.refreshRate))
        }
        guard display.apply(settings) else { throw SessionError.virtualDisplay("macOS refused the display mode") }
        self.display = display
        useSize(width: mode.width / scale, height: mode.height / scale, pixelWidth: mode.width)
    }

    /// macOS adds sizes of its own and may start with one. On a 4K monitor it
    /// picks 1920 x 1080 and scales it up.
    private func useSize(width: Int, height: Int, pixelWidth: Int) {
        func isWanted(_ mode: CGDisplayMode) -> Bool { (mode.width, mode.height, mode.pixelWidth) == (width, height, pixelWidth) }
        // A new display takes a moment to become ready. If macOS keeps refusing, a
        // softer picture is better than none.
        for _ in 0..<30 {
            if let current = CGDisplayCopyDisplayMode(id), isWanted(current) { return }
            let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
            if let wanted = modes.first(where: isWanted) { Self.configure { CGConfigureDisplayWithDisplayMode($0, id, wanted, nil) } }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Whether this screen and another show the same picture.
    var isMirrored: Bool { CGDisplayIsInMirrorSet(id) != 0 }

    /// Shows another screen's picture here, or goes back to being a separate one.
    /// Waits until macOS has done it, so don't call this on the main thread.
    func setMirrored(_ mirrored: Bool) {
        var online = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &count)
        let others = online.prefix(Int(count)).filter { $0 != id }
        Self.configure { configuration in
            if mirrored {
                let source = others.contains(CGMainDisplayID()) ? CGMainDisplayID() : others.first
                CGConfigureDisplayMirrorOfDisplay(configuration, id, source ?? kCGNullDirectDisplay)
            } else {
                CGConfigureDisplayMirrorOfDisplay(configuration, id, kCGNullDirectDisplay)
                // This screen may be the one the others copy.
                for other in others where CGDisplayMirrorsDisplay(other) == id {
                    CGConfigureDisplayMirrorOfDisplay(configuration, other, kCGNullDirectDisplay)
                }
            }
        }
        for _ in 0..<20 where isMirrored != mirrored { Thread.sleep(forTimeInterval: 0.1) }
    }

    /// Permanent, or macOS undoes it when another monitor comes or goes.
    private static func configure(_ change: (CGDisplayConfigRef?) -> Void) {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success else { return }
        change(configuration)
        CGCompleteDisplayConfiguration(configuration, .permanently)
    }

    /// What a capture depends on. If this changes, macOS doesn't report all that
    /// changed in the picture, such as black bars beside it.
    struct Layout: Equatable {
        var source: CGDirectDisplayID
        var width: Int
        var pixelWidth: Int
    }

    var layout: Layout {
        let mode = CGDisplayCopyDisplayMode(id)
        return Layout(source: CGDisplayMirrorsDisplay(id), width: mode?.width ?? 0, pixelWidth: mode?.pixelWidth ?? 0)
    }
}
