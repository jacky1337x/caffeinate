import CaffeinateCore
import SwiftUI

/// Only the Mac can offer saved profiles. The automatic keep-alive display never
/// appears as a controllable work display, even when it is the only screen online.
struct WorkDisplaySection: View {
    let store: RemoteStore
    let snapshot: MacPowerSnapshot
    @State private var removal: Removal?

    private struct Removal {
        let name: String
        let request: RemoteStatus.WorkDisplayRequest
    }

    var body: some View {
        Section(String(localized: "Work Displays")) {
            if let profiles = snapshot.workDisplays, snapshot.workDisplayRevision != nil {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 14) {
                        if store.displayResultUnknown || !store.hasRecentDisplayReport {
                            refreshPrompt
                            if !profiles.isEmpty { Divider() }
                        }
                        if profiles.isEmpty {
                            Text(String(localized: "Save a work display on your Mac to control it here."))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(profiles) { display in
                            if display.id != profiles.first?.id { Divider() }
                            row(display)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .alert(String(localized: "Unmount “\(removal?.name ?? "")”?"), isPresented: Binding(
                    get: { removal != nil }, set: { if !$0 { removal = nil } }
                ), presenting: removal) { item in
                    Button(String(localized: "Unmount"), role: .destructive) {
                        Task { await store.setWorkDisplay(item.request) }
                    }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                } message: { _ in
                    Text(String(localized: "Windows on this display may move. The saved profile will stay on your Mac."))
                }
            } else {
                Label(String(localized: "This Mac doesn’t offer remote work display controls."), systemImage: "info.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var refreshPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(store.displayResultUnknown
                  ? String(localized: "Display change unconfirmed. Refresh the Mac’s status before trying again.")
                  : String(localized: "Display status is out of date. Refresh to enable controls."),
                  systemImage: "clock.arrow.circlepath")
                .font(.subheadline)
                .foregroundStyle(CaffeinateTheme.warningOrange)
            Button(String(localized: "Refresh Status")) { Task { await store.refreshStatus() } }
                .buttonStyle(.bordered)
                .disabled(store.isSendingCommand || store.lockPending)
        }
    }

    private func row(_ display: WorkDisplayStatus) -> some View {
        let request = store.displayRequest(for: display, in: snapshot)
        let recent = store.hasRecentDisplayReport
        let tint: Color = recent ? color(for: display.state) : .secondary
        let format = "\(display.width) × \(display.height) · \(display.refreshRate) Hz" + (display.hiDPI ? " · HiDPI" : "")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: display.height > display.width ? "rectangle.portrait" : "display")
                    .foregroundStyle(tint)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: display.name)
                        .font(.subheadline.weight(.semibold))
                    Text(verbatim: format)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                if store.pendingDisplay == display.id || (recent && display.state == .connecting) {
                    ProgressView().controlSize(.small)
                }
                Text(store.pendingDisplay == display.id ? String(localized: "Sending request…")
                     : (recent ? stateLabel(display.state) : String(localized: "Unknown")))
                    .font(.subheadline)
                    .foregroundStyle(tint)
                Spacer(minLength: 0)
                if display.state != .connecting {
                    Button(display.state == .online ? String(localized: "Unmount") : String(localized: "Mount")) {
                        guard let request else { return }
                        if request.mounted {
                            Task { await store.setWorkDisplay(request) }
                        } else {
                            removal = Removal(name: display.name, request: request)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(CaffeinateTheme.shieldIndigo)
                    .disabled(request == nil)
                    .accessibilityHint(Text(verbatim: display.name))
                }
            }
            if recent && display.state == .online && !display.canUnmount {
                Text(String(localized: "This display can only be unmounted on your Mac."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if recent && (display.state == .saved || display.state == .failed) && !display.canMount {
                Text(snapshot.observedACPower == false && snapshot.autoRevertOnBattery
                     ? String(localized: "Connect the Mac to power to mount this display.")
                     : String(localized: "Mounting is unavailable. Check display settings on your Mac."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func color(for state: WorkDisplayStatus.State) -> Color {
        switch state {
        case .saved: .secondary
        case .connecting: CaffeinateTheme.shieldIndigo
        case .online: CaffeinateTheme.secureGreen
        case .failed: CaffeinateTheme.warningOrange
        }
    }

    private func stateLabel(_ state: WorkDisplayStatus.State) -> String {
        switch state {
        case .saved: String(localized: "Saved")
        case .connecting: String(localized: "Mounting…")
        case .online: String(localized: "Online")
        case .failed: String(localized: "Mount failed")
        }
    }
}
