import AppKit
import DisplayCore
import SwiftUI

/// A strip of live figures in the corner of the extra screen. Clicks go through it.
@MainActor
final class StatsOverlay {
    private let panel: NSPanel

    init(controller: DisplayController) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: StatsStrip(controller: controller))
    }

    /// Shows the strip, or moves it if the screen changed.
    func show(on display: CGDirectDisplayID) {
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        guard let content = panel.contentView,
              let area = NSScreen.screens.first(where: { $0.deviceDescription[number] as? CGDirectDisplayID == display })?.visibleFrame else { return hide() }
        let size = content.fittingSize
        let frame = NSRect(x: area.maxX - size.width - 12, y: area.maxY - size.height - 12, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        if panel.isVisible { panel.orderOut(nil) }
    }
}

private struct StatsStrip: View {
    let controller: DisplayController

    var body: some View {
        let stats = controller.stats ?? Stats()
        // Fixed widths, so the strip doesn't twitch as the figures change.
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Circle().fill(stats.isMoving ? .orange : .green).frame(width: 7, height: 7)
                Text(stats.pictureTitle).frame(width: 98, alignment: .leading)
            }
            Text("\(stats.framesPerSecond) fps").frame(width: 44, alignment: .trailing)
            Text("\(stats.usbTitle) MB/s").frame(width: 62, alignment: .trailing)
            Text("\(stats.cpuPercent)% CPU").frame(width: 58, alignment: .trailing)
        }
        .font(.system(size: 12, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(.black.opacity(0.75), in: .capsule)
        .fixedSize()
    }
}

extension Stats {
    var pictureTitle: String { isMoving ? "Smooth motion" : "Exact pixels" }
    var usbTitle: String { megabytesPerSecond.formatted(.number.precision(.fractionLength(megabytesPerSecond < 9.95 ? 1 : 0))) }
}
