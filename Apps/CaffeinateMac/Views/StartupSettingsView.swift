import AppKit
import SwiftUI

struct StartupSettingsView: View {
    let settings: StartupSettings
    @State private var confirmingHide = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(String(localized: "Open at login"), isOn: Binding(
                    get: { settings.status == .enabled || settings.status == .needsApproval },
                    set: { value in Task { await settings.setLogin(value) } }
                ))
                .disabled(settings.changing || settings.status == nil || settings.status == .unavailable)
                HStack {
                    Group {
                        if settings.changing {
                            Text(String(localized: "Updating login item…"))
                        } else {
                            switch settings.status {
                            case .enabled: Text(String(localized: "Starts in the background when you sign in."))
                            case .needsApproval: MacNoticeLabel(String(localized: "Waiting for approval in Login Items."))
                            case .unavailable: Text(String(localized: "This copy of Caffeinate is unavailable to Login Items."))
                            case .off: Text(String(localized: "Start Caffeinate manually after signing in."))
                            case nil: Text(String(localized: "Checking login item…"))
                            }
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(String(localized: "Login Items…")) { settings.showLoginItems() }
                        .controlSize(.small)
                }
                if let problem = settings.problem {
                    MacNoticeLabel(problem, tint: CaffeinateTheme.lockCrimson).font(.caption)
                }
                Divider()
                if let change = settings.changeService {
                    serviceControls(settings.service, change: change)
                    Divider()
                }
                Toggle(String(localized: "Show menu bar icon"), isOn: Binding(
                    get: { settings.showsIcon },
                    set: { if $0 { settings.setIconVisible(true) } else { confirmingHide = true } }
                ))
                Text(String(localized: "Closing the dashboard keeps protection and device connections running. Open Caffeinate from Finder to return."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(String(localized: "Quitting stops all services and ends the current timer."))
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
        Group {
            if let problem = service.problem {
                MacNoticeLabel(problem, tint: CaffeinateTheme.lockCrimson)
            } else if service.status == .needsApproval {
                MacNoticeLabel(String(localized: "Approve the background service in Login Items, then quit and reopen Caffeinate."))
            } else if service.activeSelection != nil {
                Text(String(localized: "Ready for the next launch. Quit and reopen Caffeinate to switch. Quitting ends the current timer."))
            } else if service.status == .unavailable || service.selection != nil {
                Text(String(localized: "The service is unavailable. This app is managing protection locally."))
            } else {
                Text(String(localized: "After you reopen Caffeinate, you can close the interface while protection and device connections continue. Pair devices and finish advanced setup first."))
            }
        }
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
