import SwiftUI

struct MenuPanel: View {
    @Bindable var controller: DisplayController
    @State private var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let action { Button(action.title, action: action.run).buttonStyle(.borderedProminent) }
            Divider()
            HStack {
                Text("Open at login")
                Spacer()
                Toggle("Open at login", isOn: $controller.opensAtLogin)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
            Divider()
            MenuRow(title: "Display Settings…", shortcut: "⌘,", key: ",") { controller.openDisplaySettings() }
            MenuRow(title: "Quit", shortcut: "⌘Q", key: "q") { NSApp.terminate(nil) }
        }
        .padding(14)
        .frame(width: 290)
        .task(id: isOpen) {
            // The panel's view outlives its window, so measure only while it shows.
            while isOpen, !Task.isCancelled {
                controller.refreshCPU()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in isOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in isOpen = false }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "display.2")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(controller.status.tint, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.status.title).font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle("Extra display", isOn: $controller.isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .accessibilityElement(children: .contain)
    }

    private var detail: String {
        guard case .connected(_, let detail) = controller.status, let cpu = controller.cpuPercent else { return controller.status.detail }
        return "\(detail)\nExact pixels when still, \(cpu)% CPU"
    }

    private var action: (title: String, run: () -> Void)? {
        switch controller.status {
        case .needsPermission: ("Open System Settings", controller.openScreenRecordingSettings)
        case .inUse("InstantView"): ("Quit InstantView", controller.quitInstantView)
        default: nil
        }
    }
}

private struct MenuRow: View {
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
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(.rect)
            .background(isHovered ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key)
        .padding(.horizontal, -6)
        .padding(.vertical, -4)
        .onHover { isHovered = $0 }
    }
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
        case .connected(_, let detail): detail
        case .paused: "Your Mac is locked or its screens are asleep."
        case .failed(let reason): "\(reason) Trying again soon."
        }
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
