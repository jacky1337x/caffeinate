import AppKit
import CaffeinateCore
import SwiftUI

/// The interface owns only its appearance and login preferences. Every live
/// control reads the last confirmed service reply, including after a reconnect.
struct ServiceDashboardView: View {
    let client: ServiceClient
    let startup: StartupSettings
    let detach: () -> Void
    let quit: () -> Void
    let disable: () -> Void

    @State private var showingPreferences = false
    @State private var confirmingDisable = false
    @State private var confirmingHide = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let problem = client.problem { warning(problem) }
                    if client.connected, let snapshot = client.snapshot {
                        liveControls(snapshot)
                            .disabled(client.busy)
                    } else if client.inactive {
                        ContentUnavailableView {
                            Label(String(localized: "Stopped"), systemImage: "pause.circle")
                        } description: {
                            Text(String(localized: "No active session found. Start a new session to apply your saved settings."))
                        }
                    } else if let status = client.snapshot?.status {
                        warning(String(localized: "Current status unknown. Showing the last report from this Mac."))
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(status.mode.displayName).font(.headline)
                                observations(status)
                                Text(keeperName(status))
                            }
                            .padding(8)
                            .foregroundStyle(.secondary)
                        }
                    }
                    DisclosureGroup(isExpanded: $showingPreferences) {
                        preferences.padding(.top, 8)
                    } label: {
                        Label(String(localized: "Login & Background"), systemImage: "gearshape")
                            .font(.headline)
                    }
                    .padding(.horizontal, 3)
                }
                .groupBoxStyle(MacSettingsGroupStyle())
                .padding(.horizontal, 24).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { refreshPreferences() }
        .onChange(of: startup.service.problem) { if startup.service.problem != nil { showingPreferences = true } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPreferences()
        }
        .alert(String(localized: "Disable the background service?"), isPresented: $confirmingDisable) {
            Button(String(localized: "Disable and Quit"), role: .destructive, action: disable)
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This ends the timer, stops protection and disconnects devices. Reopen Caffeinate to use the full dashboard."))
        }
        .alert(String(localized: "Hide the menu bar icon?"), isPresented: $confirmingHide) {
            Button(String(localized: "Hide Icon")) { startup.setIconVisible(false) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Caffeinate will keep running. Reopen the app from Finder or Spotlight to change settings or quit."))
        }
    }

    private func refreshPreferences() {
        startup.refresh()
        startup.service.refresh()
    }

    private var header: some View {
        HStack(spacing: 12) {
            MacDisplayArtwork(isBuiltin: true)
                .frame(width: 86, height: 52).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Background Service")).font(.title2.weight(.semibold))
                HStack {
                    Image(systemName: client.connected ? "checkmark.circle.fill" : "questionmark.circle")
                        .foregroundStyle(client.connected ? Color.green : .secondary).accessibilityHidden(true)
                    Text(client.connected ? String(localized: "Connected") : String(localized: "Not connected"))
                    if !client.inactive, let date = client.snapshot?.status.observedAt {
                        let time = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .numeric,
                                                  time: .standard)
                        Text(String(localized: "Last sync · \(time)")).monospacedDigit()
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if client.busy { ProgressView().controlSize(.small) }
            if client.connected, let status = client.snapshot?.status {
                Button {
                    client.send(.lock)
                } label: {
                    Label(status.lockPending ? String(localized: "Lock Pending") : String(localized: "Lock Screen"),
                          systemImage: "lock.fill")
                }
                .disabled(client.busy || status.lockPending || status.locked == true)
            } else if client.inactive, startup.service.activeSelection != nil {
                Button(String(localized: "Start Service")) { client.start() }
                    .disabled(client.busy || startup.service.changing)
            } else {
                Button(String(localized: "Reconnect")) { client.reconnect() }
                    .disabled(client.busy)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func liveControls(_ snapshot: ServiceSnapshot) -> some View {
        let status = snapshot.status
        if let message = snapshot.warning {
            HStack {
                warning(message)
                if status.revocationPending == true {
                    Spacer()
                    Button(String(localized: "Retry")) { client.send(.retryRevocations) }
                }
            }
        }
        if snapshot.canRestoreSystemSleep || status.sleepChangePending || status.sleepRestorePending == true {
            HStack {
                warning(status.sleepChangePending ? String(localized: "Checking the administrator action…") :
                    String(localized: "Caffeinate has a system sleep change to restore. Restoring it may require administrator approval."))
                Spacer()
                Button(String(localized: "Restore System Sleep")) { client.send(.restoreSleep) }
                    .disabled(!snapshot.canRestoreSystemSleep || status.sleepChangePending)
            }
        }
        observations(status)
        SessionControls(mode: status.mode, strategy: status.strategy, keeper: keeperName(status),
                        rule: status.ruleSources["mode"], deadline: status.expiresAt, afterTimer: nil,
                        displayOn: snapshot.keepDisplayAwake, setMode: { client.send(.mode($0, nil)) },
                        setDuration: { duration in
                            if duration == .indefinite {
                                if status.expiresAt != nil { client.send(.cancelTimer) }
                            } else {
                                client.send(.mode(status.mode == .off ? .standard : status.mode, duration))
                            }
                        },
                        cancel: { client.send(.cancelTimer) }, setDisplay: { client.send(.displayAwake($0)) },
                        setStrategy: { client.send(.strategy($0)) })

        DisclosureGroup {
            VStack(spacing: 9) {
                resource(String(localized: "Prevent idle sleep (-i)"), status.resources["idle"])
                resource(String(localized: "Prevent display sleep (-d)"), status.resources["display"])
                resource(String(localized: "Prevent system sleep on AC"), status.resources["system"])
                resource(String(localized: "Disable System Sleep"), status.resources["sleepDisabled"])
            }
            .font(.callout).padding(14).macGroupSurface().padding(.top, 8)
        } label: {
            Label(String(localized: "Power settings in effect"), systemImage: "bolt.shield")
                .font(.headline)
        }
        .padding(.horizontal, 3)
        if !snapshot.workDisplays.isEmpty { workDisplays(snapshot) }
        HStack {
            Label(String(localized: "\(String(snapshot.connected)) connected · \(String(snapshot.paired)) paired"),
                  systemImage: "iphone")
            Spacer()
            Text(snapshot.listeningPort.map { String(localized: "Listening on port \(String($0))") }
                ?? String(localized: "Not listening"))
        }
        .font(.callout).foregroundStyle(.secondary)
        if !status.configurationValid || status.configurationStale {
            HStack {
                warning(String(localized: "Check the configuration file and reload it."))
                Spacer()
                Button(String(localized: "Reload")) { client.send(.reload) }
            }
        }
    }

    private func observations(_ status: LocalStatus) -> some View {
        let unknown = String(localized: "Unknown")
        return MacObservationStrip(
            power: status.acPower.map { $0 ? String(localized: "Power adapter") : String(localized: "Battery") } ?? unknown,
            onAC: status.acPower,
            lid: status.lidClosed.map { $0 ? String(localized: "Closed") : String(localized: "Open") } ?? unknown,
            lock: status.locked.map { $0 ? String(localized: "Locked") : String(localized: "Unlocked") } ?? unknown,
            locked: status.locked,
            displays: status.externalDisplays.map(String.init) ?? unknown
        )
    }

    private func resource(_ label: String, _ reading: LocalStatus.Resource?) -> some View {
        let actual = reading?.active
        let value = actual.map { $0 ? String(localized: "Active") : String(localized: "Off") } ?? String(localized: "Unknown")
        return LabeledContent(label) {
            if reading?.requested == true && actual != true { MacNoticeLabel(value) }
            else { Text(value) }
        }
    }

    private func keeperName(_ status: LocalStatus) -> String {
        (VirtualDisplayState(rawValue: status.virtualDisplay) ?? .unknown).displayName
    }

    private func workDisplays(_ snapshot: ServiceSnapshot) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(snapshot.workDisplays) { display in
                    let online = display.state == .online
                    HStack {
                        Text(display.name).lineLimit(1).truncationMode(.middle).help(display.name)
                        Spacer()
                        switch display.state {
                        case .saved: Text(String(localized: "Saved"))
                        case .connecting: Text(String(localized: "Mounting…"))
                        case .online: Text(String(localized: "Online"))
                        case .failed: MacNoticeLabel(String(localized: "Mount failed"), tint: CaffeinateTheme.lockCrimson)
                        }
                        Button(online ? String(localized: "Unmount") : String(localized: "Mount")) {
                            client.send(.workDisplay(display.id, !online, snapshot.displayRevision))
                        }
                        .disabled(online ? !display.canUnmount : !display.canMount)
                    }
                }
                if snapshot.status.configurationValid && !snapshot.status.configurationStale &&
                    snapshot.workDisplays.contains(where: { $0.state == .online && !$0.canUnmount }) {
                    warning(String(localized: "Your Mac may sleep and disconnect. Connect another display or open the lid first."))
                }
            }
            .padding(8)
        } label: {
            Label(String(localized: "Work Displays"), systemImage: "display.2")
        }
    }

    private var preferences: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                VStack(spacing: 12) {
                    Toggle(String(localized: "Open at login"), isOn: Binding(
                        get: { startup.status == .enabled || startup.status == .needsApproval },
                        set: { enabled in Task { await startup.setLogin(enabled) } }
                    ))
                    .disabled(startup.changing || startup.status == nil || startup.status == .unavailable)
                    Divider()
                    Toggle(String(localized: "Show menu bar icon"), isOn: Binding(
                        get: { startup.showsIcon },
                        set: { if $0 { startup.setIconVisible(true) } else { confirmingHide = true } }
                    ))
                    HStack { Spacer()
                    Button(String(localized: "Login Items…")) { startup.showLoginItems() }
                        .controlSize(.small)
                    }
                }
                .toggleStyle(MacPreferenceSwitch())
                if let problem = startup.problem { warning(problem) }
                if let problem = startup.service.problem, problem != client.problem { warning(problem) }
                if startup.status == .needsApproval || startup.service.status == .needsApproval {
                    warning(String(localized: "Waiting for approval in Login Items."))
                } else if startup.status == .unavailable || startup.service.status == .unavailable {
                    warning(String(localized: "This copy of Caffeinate is unavailable to Login Items."))
                }
                Divider()
                HStack(spacing: 14) {
                    Text(String(localized: "To pair devices or change advanced settings, disable the service and reopen Caffeinate."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(String(localized: "Disable Background Service…")) { confirmingDisable = true }
                        .disabled(client.busy || startup.changing || startup.service.changing)
                }
            }
            .padding(8)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(client.connected
                ? String(localized: "Closing the interface leaves the service running. Quitting stops protection and ends the timer.")
                : String(localized: "Quitting checks for pending sleep changes and ends any remaining timer."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(String(localized: "Quit Caffeinate"), action: quit)
                    .disabled(client.busy || startup.service.changing)
                Spacer()
                Button(String(localized: "Close Interface Only"), action: detach)
                    .buttonStyle(.borderedProminent)
                    .disabled(client.busy || startup.service.changing)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .background(.bar)
    }

    private func warning(_ text: String) -> some View {
        MacNoticeLabel(text).font(.callout)
    }
}
