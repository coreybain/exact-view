import DisplayCore
import SwiftUI

struct MenuPanel: View {
    @Bindable var controller: DisplayController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader(status: controller.status, isOn: $controller.isOn)
            switch controller.status {
            case .needsPermission: FixButton(title: "Open System Settings", action: controller.openScreenRecordingSettings)
            case .inUse("InstantView"): FixButton(title: "Quit InstantView", action: controller.quitInstantView)
            case .connected:
                StatsCard(controller: controller)
            default: EmptyView()
            }
            OptionsCard(controller: controller)
            PanelCommands(controller: controller)
        }
        .padding(14)
        .frame(width: 310)
        // The panel's view outlives its window, so measure only while it shows.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in controller.panelIsOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in controller.panelIsOpen = false }
    }
}

private struct PanelHeader: View {
    let status: DisplayController.Status
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "display.2")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(status.tint.gradient, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.title).font(.headline)
                Text(status.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle("Extra display", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .accessibilityElement(children: .contain)
    }
}

private struct FixButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
    }
}

private struct StatsCard: View {
    let controller: DisplayController

    var body: some View {
        let stats = controller.stats
        HStack(spacing: 0) {
            Figure(value: stats?.isMoving == true ? "Smooth" : "Exact", unit: stats?.isMoving == true ? "motion" : "pixels")
            Figure(value: stats.map { "\($0.framesPerSecond)" }, unit: "frames/s")
            Figure(value: stats?.usbTitle, unit: "MB/s")
            Figure(value: stats.map { "\($0.cpuPercent)%" }, unit: "CPU")
        }
        .padding(.vertical, 9)
        .card()
    }

    private struct Figure: View {
        let value: String?
        let unit: String

        var body: some View {
            VStack(spacing: 1) {
                Text(value ?? "–").font(.system(size: 14, weight: .semibold)).monospacedDigit()
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct OptionsCard: View {
    @Bindable var controller: DisplayController

    var body: some View {
        VStack(spacing: 0) {
            if case .connected = controller.status {
                ScreenUseRow(isMirrored: Binding(get: { controller.isMirrored }, set: { controller.setMirrored($0) }))
                Divider().padding(.leading, 40)
            }
            OptionRow(title: "Stats on screen", symbol: "gauge.with.needle", isOn: $controller.showsStats)
            Divider().padding(.leading, 40)
            OptionRow(title: "HiDPI", caption: controller.status.hiDPICaption, symbol: "textformat.size", isOn: $controller.usesHiDPI)
            Divider().padding(.leading, 40)
            if controller.hasLid {
                OptionRow(title: "Off while the lid is closed", symbol: "laptopcomputer", isOn: $controller.turnsOffWithLidClosed)
                Divider().padding(.leading, 40)
            }
            OptionRow(title: "Open at login", symbol: "power", isOn: $controller.opensAtLogin)
        }
        .card()
    }
}

private struct ScreenUseRow: View {
    @Binding var isMirrored: Bool

    var body: some View {
        SettingRow(title: "Use as", symbol: "rectangle.on.rectangle") {
            Picker("Use this screen as", selection: $isMirrored) {
                Text("Extended").tag(false)
                Text("Mirrored").tag(true)
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }
}

private struct OptionRow: View {
    let title: String
    var caption: String?
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title: title, caption: caption, symbol: symbol) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.mini)
        }
    }
}

private struct SettingRow<Control: View>: View {
    let title: String
    var caption: String?
    let symbol: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                if let caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            control.labelsHidden()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

private struct PanelCommands: View {
    let controller: DisplayController

    var body: some View {
        VStack(spacing: 0) {
            CommandRow(title: "Display Settings…", shortcut: "⌘,", key: ",") { controller.openDisplaySettings() }
            CommandRow(title: "Help", shortcut: "⌘?", key: "?") { controller.openHelp() }
            CommandRow(title: "Quit Exact View", shortcut: "⌘Q", key: "q") { NSApp.terminate(nil) }
        }
        .padding(.bottom, -4)
    }
}

private struct CommandRow: View {
    let title: String
    let shortcut: String
    let key: KeyEquivalent
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(shortcut).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(.rect)
            .background(isHovered ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key)
        .onHover { isHovered = $0 }
    }
}

private extension View {
    func card() -> some View { background(.primary.opacity(0.06), in: .rect(cornerRadius: 12)) }
}

extension DisplayController.Status {
    var title: String {
        switch self {
        case .off: "Extra display off"
        case .noDongle: "No dongle connected"
        case .needsPermission: "Allow Screen Recording"
        case .inUse(let app): app == "InstantView" ? "InstantView is running" : "Dongle in use"
        case .connecting: "Connecting…"
        case .connected(let name, _): name
        case .paused: "Paused"
        case .failed: "Couldn't start the display"
        }
    }

    var detail: String {
        switch self {
        case .off: "Turn it on to use your monitor."
        case .noDongle: "Plug it in and the display comes back."
        case .needsPermission: "macOS needs this before the app can send your desktop to the monitor. Reopen the app afterwards."
        case .inUse(let app): "Quit \(app == "InstantView" ? "it" : "the other app") and this one takes over the dongle."
        case .connecting: "This takes a few seconds."
        case .connected(_, let mode): "\(mode.width) × \(mode.height), \(mode.refreshRate) Hz"
        case .paused: "Your Mac is locked, asleep or closed."
        case .failed(let reason): "\(reason) Trying again soon."
        }
    }

    var hiDPICaption: String {
        guard case .connected(_, let mode) = self else { return "Everything twice as big, like Retina" }
        return "Twice as big, like \(mode.width / 2) × \(mode.height / 2)"
    }

    var tint: Color {
        switch self {
        case .connected: .accentColor
        case .needsPermission, .inUse, .failed: .orange
        case .off, .noDongle, .connecting, .paused: .gray
        }
    }

    var menuBarSymbol: String {
        switch self {
        case .needsPermission, .inUse, .failed: "display.trianglebadge.exclamationmark"
        default: "display.2"
        }
    }
}
