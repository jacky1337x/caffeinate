import AppKit
import SwiftUI

struct StartupSettingsView: View {
    let settings: StartupSettings
    @State private var confirmingHide = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                LoginItemControls(settings: settings)
                Divider()
                if let change = settings.changeService {
                    serviceControls(settings.service, change: change)
                    Divider()
                }
                Toggle(String(localized: "Show menu bar icon"), isOn: Binding(
                    get: { settings.showsIcon },
                    set: { if $0 { settings.setIconVisible(true) } else { confirmingHide = true } }
                ))
                Text(String(localized: "If you hide the icon, reopen Caffeinate from Finder or Spotlight."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(String(localized: "Quitting stops keep-awake protection, ends timers and disconnects devices."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(String(localized: "Quit Caffeinate")) { SessionTermination.request() }
                        .controlSize(.small)
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(String(localized: "Login & Background"), systemImage: "power")
        }
        .onAppear { settings.refresh(); settings.service.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settings.refresh()
            settings.service.refresh()
        }
        .alert(String(localized: "Hide the menu bar icon?"), isPresented: $confirmingHide) {
            Button(String(localized: "Hide Icon")) { settings.setIconVisible(false) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Caffeinate will keep running. Reopen the app from Finder or Spotlight to change settings or quit."))
        }
    }

    @ViewBuilder
    private func serviceControls(_ service: ServiceRegistration, change: @escaping (Bool) async -> Void) -> some View {
        Toggle(String(localized: "Use a separate background service"), isOn: Binding(
            get: { service.selection != nil },
            set: { enabled in Task { await change(enabled) } }
        ))
        .disabled(service.changing || service.status == nil || service.status == .unavailable && service.selection == nil)
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 7) {
            explanation(String(localized: "Off (default)"),
                        String(localized: "When you close the window, the app keeps protection, timers and iPhone controls running."))
            explanation(String(localized: "When on"),
                        String(localized: "Choose “Close Interface Only” to quit the app’s interface. A separate service keeps those features running."))
            explanation(String(localized: "Limitations"),
                        String(localized: "The menu bar opens a compact dashboard. Pairing, relay settings and rule editing require the full dashboard."))
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)

        Group {
            if let problem = service.problem {
                MacNoticeLabel(problem, tint: CaffeinateTheme.lockCrimson)
            } else if service.status == .needsApproval {
                MacNoticeLabel(String(localized: "Approve the service in Login Items, then quit and reopen Caffeinate. Quitting ends the current timer."))
            } else if service.activeSelection != nil {
                Text(String(localized: "Quit and reopen Caffeinate to switch to the service. Quitting ends the current timer."))
            } else if service.status == .unavailable || service.selection != nil {
                MacNoticeLabel(String(localized: "The service is unavailable. This app is managing protection locally."))
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func explanation(_ title: String, _ detail: String) -> some View {
        GridRow {
            Text(title).fontWeight(.semibold).fixedSize()
            Text(detail)
                .foregroundStyle(.primary.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Login is a separate preference in both the full and compact dashboards.
struct LoginItemControls: View {
    let settings: StartupSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(String(localized: "Open at login"), isOn: Binding(
                get: { settings.loginRequested },
                set: { value in Task { await settings.setLogin(value) } }
            ))
            .disabled(!settings.canChangeLogin)
            HStack(spacing: 12) {
                status
                    .foregroundStyle(.primary.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(String(localized: "Login Items…")) { settings.showLoginItems() }
                    .controlSize(.small)
                    .fixedSize()
            }
            .font(.callout)
            if let problem = settings.problem {
                MacNoticeLabel(problem, tint: CaffeinateTheme.lockCrimson).font(.callout)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if settings.changing {
            Text(String(localized: "Updating login item…"))
        } else {
            switch settings.status {
            case .enabled:
                Text(String(localized: "Caffeinate starts at login whether the separate service is on or off."))
            case .needsApproval:
                MacNoticeLabel(String(localized: "Allow Caffeinate in Login Items to start it when you sign in."))
            case .unavailable:
                Text(String(localized: "This copy of Caffeinate is unavailable to Login Items."))
            case .off, .notFound:
                Text(String(localized: "To start Caffeinate when you sign in, turn on just this switch."))
            case nil:
                Text(String(localized: "Checking login item…"))
            }
        }
    }
}
