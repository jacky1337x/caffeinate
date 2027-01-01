import AppKit
import CaffeinateCore
import SwiftUI

/// Show the configured policy alongside observable facts. A listening TCP
/// port alone cannot establish local network authorization or reachability.
struct AccessSettingsView: View {
    let appState: AppState
    private var notices: MonitorNotifications { appState.notifications }

    // System interfaces are fixed for this process. A telemetry refresh
    // shouldn't reopen the framework or rescan the Objective-C method tables.
    private static let displayInterface = VirtualDisplayRuntime() != nil
    private static let lockInterface = ScreenLocker.isAvailable

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                row(String(localized: "Notification access"), "bell", permissionLabel)
                if notices.permission == .denied || notices.permission == .quiet {
                    HStack {
                        Text(String(localized: "In System Settings, choose Notifications, then Caffeinate."))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if let settings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                            Button(String(localized: "Open System Settings")) { NSWorkspace.shared.open(settings) }
                                .controlSize(.small)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                row(String(localized: "Direct connections"), "network", listenerLabel)
                row(String(localized: "Relay"), "arrow.triangle.branch", relayLabel)
                row(String(localized: "Monitoring summary sharing"), "chart.bar", enabled(appState.shareMonitoring))
                if !appState.remoteStorageUnavailable && (appState.lanServerEnabled && appState.listeningPort == nil || relayFailed) {
                    note(String(localized: "Check the port and connection status under Network & Relay in the full dashboard."))
                }
                Divider()
                row("caff", "terminal", cliLabel)
                row("MCP", "puzzlepiece.extension", mcpLabel)
                row(String(localized: "System sleep (pmset)"), "lock.shield", appState.sleepStatus)
                note(sleepOwnership)
                Divider()
                row(String(localized: "Virtual Displays"), "display.2",
                    Self.displayInterface ? String(localized: "System interface available")
                                          : String(localized: "Unavailable · virtual displays stay off"))
                row(String(localized: "Screen locking"), "lock",
                    Self.lockInterface ? String(localized: "System interface available")
                                       : String(localized: "Unavailable · lock your Mac manually"))
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(String(localized: "Permissions & Access"), systemImage: "hand.raised")
        }
        .task { await notices.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notices.refresh() }
        }
    }

    private func row(_ name: String, _ icon: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).frame(width: 18).accessibilityHidden(true)
            Text(name)
            Spacer(minLength: 10)
            Text(value).monospacedDigit().foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ message: String) -> some View {
        Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var permissionLabel: String {
        if notices.requesting { return String(localized: "Requesting access…") }
        switch notices.permission {
        case .unknown: return String(localized: "Unknown")
        case .notRequested: return String(localized: "Not requested")
        case .denied: return String(localized: "Denied by macOS")
        case .quiet: return String(localized: "Allowed without banners")
        case .allowed: return String(localized: "Allowed by macOS")
        }
    }

    private var listenerLabel: String {
        guard appState.lanServerEnabled else { return String(localized: "Disabled") }
        guard !appState.remoteStorageUnavailable else { return String(localized: "Unavailable") }
        guard let port = appState.listeningPort else { return String(localized: "Enabled · not listening") }
        return String(localized: "Listening on port \(String(port))")
    }

    private var relayFailed: Bool {
        appState.relayEnabled && appState.relayStates.values.contains { if case .failed = $0 { true } else { false } }
    }

    private var relayLabel: String {
        guard appState.relayEnabled else { return String(localized: "Disabled") }
        guard !appState.remoteStorageUnavailable else { return String(localized: "Unavailable") }
        if relayFailed { return String(localized: "Check relay settings") }
        let enabled = appState.relayRoutes.values.flatMap { $0 }.filter(\.enabled)
        let count = enabled.count
        guard count > 0 else { return String(localized: "Enabled · no routes") }
        let registered = enabled.filter { $0.state == .waiting || $0.state == .connected }.count
        return String(localized: "Registered \(String(registered)) of \(String(count))")
    }

    private var cliLabel: String {
        guard appState.cliProblem == nil else { return String(localized: "Unavailable") }
        return enabled(appState.configuration?.preferences?.cli)
    }

    private var mcpLabel: String {
        guard appState.configuration?.problem == nil else { return String(localized: "Unavailable") }
        let preferences = appState.configuration?.preferences
        if preferences?.mcp == true && (preferences?.cli == false || appState.cliProblem != nil) {
            return String(localized: "Settings only")
        }
        return enabled(preferences?.mcp)
    }

    private func enabled(_ value: Bool?) -> String {
        guard let value else { return String(localized: "Unknown") }
        return value ? String(localized: "Enabled") : String(localized: "Disabled")
    }

    private var sleepOwnership: String {
        if appState.isChangingSleep { return String(localized: "Checking the administrator action…") }
        if appState.canRestoreSystemSleep {
            return String(localized: "Caffeinate has a system sleep change to restore. Restoring it may require administrator approval.")
        }
        return String(localized: "No system sleep change to restore. Administrator approval is required to change this setting.")
    }
}
