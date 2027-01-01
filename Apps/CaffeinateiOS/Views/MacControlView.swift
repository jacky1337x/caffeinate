import SwiftUI
import CaffeinateCore

/// Primary iOS Operate-mode remote control surface for an authenticated Mac host.
struct MacControlView: View {
    @Bindable var store: RemoteStore
    let peer: PairedPeer
    let onShowDevices: () -> Void

    var body: some View {
        List {
            if let error = store.errorMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(CaffeinateTheme.lockCrimson)
                        Text(error)
                            .font(.subheadline)
                        Spacer()
                        Button(String(localized: "Close")) { store.errorMessage = nil }
                            .font(.caption)
                    }
                }
            } else if store.lockPending {
                Section {
                    Label(store.isSendingCommand ? String(localized: "Sending lock request…")
                                                 : String(localized: "Lock requested. Waiting for confirmation…"),
                          systemImage: "clock")
                        .font(.subheadline)
                }
            } else if let toast = store.toastMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(CaffeinateTheme.secureGreen)
                        Text(toast)
                            .font(.subheadline)
                        Spacer()
                        Button(String(localized: "OK")) { store.toastMessage = nil }
                            .font(.caption)
                    }
                }
            }

            if let snap = store.snapshot {
                statusHeroSection(snap)
                Section {
                    if let route = store.currentRoute {
                        NavigationLink {
                            ConnectionSettingsView(store: store, peer: peer)
                        } label: {
                            HStack(spacing: 6) {
                                Text(String(localized: "Connection Settings"))
                                Spacer()
                                Image(systemName: route.icon).foregroundStyle(.tint).accessibilityHidden(true)
                                Text(store.currentRelayHost ?? route.label)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                        }
                        .accessibilityIdentifier("mac.connectionSettings")
                    }
                    if let lastSync = store.lastSync {
                        LabeledContent(String(localized: "Last sync"), value: lastSync.formatted(date: .abbreviated, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                quickLockSection(snap)
                if snap.monitoring != nil {
                    MonitoringSection(store: store)
                }
                awakeControlSection(snap)
                hardwareTelemetrySection(snap)
                WorkDisplaySection(store: store, snapshot: snap)
                displaysSection(snap)
                eventsSection(snap)
            } else {
                if let report = store.lastReport {
                    LastReportSection(report: report, store: store)
                }
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(String(localized: "Connected securely. Syncing power status…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await store.refreshStatus()
        }
    }

    // MARK: - Sections

    private func statusHeroSection(_ snap: MacPowerSnapshot) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: CaffeinateTheme.symbol(for: snap.awakeMode))
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(CaffeinateTheme.accent(for: snap.awakeMode))
                        .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(snap.awakeMode.displayName)
                            .font(.title3.weight(.semibold))
                        Text(verbatim: "\(snap.modelIdentifier) · macOS \(snap.osVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)

                    lockBadge(snap)
                }

                Divider()

                HStack(spacing: 12) {
                    Label(String(localized: "End-to-end encrypted"), systemImage: "lock.shield.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(CaffeinateTheme.secureGreen)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    if let exp = snap.expiresAt {
                        Label(String(localized: "\(DurationFormatter.formatRemaining(until: exp)) left"), systemImage: "timer")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            onShowDevices()
                        } label: {
                            Text(peer.fingerprint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func quickLockSection(_ snap: MacPowerSnapshot) -> some View {
        let confirmedLocked = snap.observedScreenLocked == true
        return Section {
            Button {
                Task { await store.lockMacScreen(on: snap.deviceId) }
            } label: {
                HStack {
                    Spacer()
                    if store.lockPending {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "lock.fill")
                            .font(.body.weight(.semibold))
                        Text(confirmedLocked ? String(localized: "Mac locked") : String(localized: "Lock Mac"))
                            .font(.body.weight(.semibold))
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(confirmedLocked ? Color.secondary : CaffeinateTheme.lockCrimson)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.clear)
            .disabled(store.isSendingCommand || store.lockPending || confirmedLocked)
            .accessibilityIdentifier("mac.lock")
        } footer: {
            if snap.awakeMode == .clamshellShield && snap.clamshellStrategy == .virtualDisplayOnLock {
                Text(String(localized: "Depending on your settings, your Mac may connect a virtual display before locking."))
            }
        }
    }

    private func awakeControlSection(_ snap: MacPowerSnapshot) -> some View {
        Section(String(localized: "Keep Awake Controls")) {
            Picker(String(localized: "Awake Mode"), selection: Binding(
                get: { snap.awakeMode },
                set: { newMode in
                    Task { await store.setAwake(on: snap.deviceId, mode: newMode) }
                }
            )) {
                ForEach(AwakeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .disabled(store.isSendingCommand || store.lockPending)

            if snap.awakeMode == .clamshellShield {
                Picker(String(localized: "Clamshell Strategy"), selection: Binding(
                    get: { snap.clamshellStrategy },
                    set: { newStrategy in
                        Task { await store.setAwake(on: snap.deviceId, mode: .clamshellShield, strategy: newStrategy) }
                    }
                )) {
                    ForEach(ClamshellStrategy.allCases.filter {
                        !$0.usesSystemDisableSleep || $0 == snap.clamshellStrategy
                    }) { strategy in
                        Text(strategy.displayName).tag(strategy).disabled(strategy.usesSystemDisableSleep)
                    }
                }
                .disabled(store.isSendingCommand || store.lockPending)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Quick Timer"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AwakeDuration.presets, id: \.self) { preset in
                            Button(preset.displayName) {
                                let targetMode = snap.awakeMode == .off ? AwakeMode.clamshellShield : snap.awakeMode
                                Task { await store.setAwake(on: snap.deviceId, mode: targetMode, duration: preset) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isSendingCommand || store.lockPending)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func hardwareTelemetrySection(_ snap: MacPowerSnapshot) -> some View {
        Section(String(localized: "Mac Status")) {
            if let closed = snap.observedLidClosed {
                telemetryRow(
                    icon: closed ? "laptopcomputer.slash" : "laptopcomputer",
                    title: String(localized: "Lid"),
                    value: closed ? String(localized: "Closed") : String(localized: "Open"),
                    valueColor: closed
                        ? (snap.isProtectedAgainstClamshellDropout ? CaffeinateTheme.secureGreen : CaffeinateTheme.warningOrange)
                        : .primary
                )
            } else {
                unknownRow(String(localized: "Lid"))
            }

            telemetryRow(
                icon: snap.virtualDisplayActive ? "rectangle.dashed.badge.record" : "rectangle.dashed",
                title: String(localized: "Keep-alive Display"),
                value: snap.virtualDisplayStatusText,
                valueColor: snap.virtualDisplayActive ? CaffeinateTheme.secureGreen : .secondary
            )

            telemetryRow(
                icon: "moon.zzz",
                title: String(localized: "System Sleep"),
                value: snap.systemSleepStateKnown == false ? String(localized: "Unknown") : (snap.systemSleepDisabled ? String(localized: "Disabled (1)") : String(localized: "Allowed (0)")),
                valueColor: snap.systemSleepDisabled ? CaffeinateTheme.shieldIndigo : .secondary
            )

            if let onAC = snap.observedACPower {
                telemetryRow(
                    icon: onAC ? "bolt.fill" : "battery.75percent",
                    title: String(localized: "Power Source"),
                    value: powerText(onAC: onAC, percent: snap.batteryPercent),
                    valueColor: onAC ? CaffeinateTheme.secureGreen : CaffeinateTheme.warningOrange
                )
            } else {
                unknownRow(String(localized: "Power Source"))
            }

            if let locked = snap.observedScreenLocked {
                telemetryRow(
                    icon: "clock",
                    title: locked ? String(localized: "Time Locked") : String(localized: "Idle Time"),
                    value: locked
                        ? (snap.lockedSince.map { DurationFormatter.formatIdle(seconds: Date().timeIntervalSince($0)) } ?? String(localized: "Locked"))
                        : DurationFormatter.formatIdle(seconds: snap.idleSeconds),
                    valueColor: .primary
                )
            } else {
                unknownRow(String(localized: "Screen Lock"))
            }

            Toggle(String(localized: "Pause clamshell protection on battery"), isOn: Binding(
                get: { snap.autoRevertOnBattery },
                set: { enabled in
                    Task { await store.setAutoRevertOnBattery(enabled, on: snap.deviceId) }
                }
            ))
            .disabled(store.isSendingCommand || store.lockPending || snap.clamshellStrategy.usesSystemDisableSleep)
        }
    }

    private func displaysSection(_ snap: MacPowerSnapshot) -> some View {
        Section {
            if snap.displayListKnown == false {
                Text(String(localized: "Display list unavailable"))
                    .foregroundStyle(.secondary)
            } else if snap.displays.isEmpty {
                Text(String(localized: "No displays online"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(snap.displays) { display in
                    let work = snap.workDisplays?.first {
                        display.isVirtual && $0.state == .online && $0.displayID == display.id
                    }
                    HStack(spacing: 10) {
                        Image(systemName: display.isVirtual ? "rectangle.dashed.badge.record" : (display.isBuiltin ? "laptopcomputer" : "display"))
                            .foregroundStyle(display.isVirtual ? CaffeinateTheme.secureGreen : .primary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: work?.name ?? display.displayName)
                                .font(.subheadline.weight(.medium))
                            Text(verbatim: "ID #\(display.id) · \(display.resolutionText)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if work != nil {
                            Text(String(localized: "Work"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(CaffeinateTheme.shieldIndigo)
                        } else if display.isVirtual {
                            Text(String(localized: "Virtual"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(CaffeinateTheme.secureGreen)
                        } else if display.isMain {
                            Text(String(localized: "Main"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(CaffeinateTheme.shieldIndigo)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text(String(localized: "Displays"))
                Spacer()
                if snap.displayDropoutCount > 0 {
                    Text(String(localized: "Disconnects: \(String(snap.displayDropoutCount))"))
                        .foregroundStyle(CaffeinateTheme.warningOrange)
                }
            }
        }
    }

    private func eventsSection(_ snap: MacPowerSnapshot) -> some View {
        Section(String(localized: "Recent Events")) {
            if snap.recentEvents.isEmpty {
                Text(String(localized: "No events yet"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(snap.recentEvents.prefix(10)) { event in
                    let text = event.localizedText
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: CaffeinateTheme.eventSymbol(for: event.kind))
                            .foregroundStyle(CaffeinateTheme.eventTint(for: event.kind))
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(text.title)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(event.timestamp, format: .dateTime.hour().minute().second())
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if !text.detail.isEmpty {
                                Text(text.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func lockBadge(_ snap: MacPowerSnapshot) -> some View {
        let title: String
        let icon: String
        let tint: Color
        if let locked = snap.observedScreenLocked {
            title = locked ? String(localized: "Locked") : String(localized: "Unlocked")
            icon = locked ? "lock.fill" : "lock.open.fill"
            tint = locked ? CaffeinateTheme.lockCrimson : CaffeinateTheme.secureGreen
        } else {
            title = String(localized: "Lock unknown")
            icon = "questionmark.circle"
            tint = CaffeinateTheme.warningOrange
        }
        return HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.12), in: Capsule())
        .layoutPriority(1)
    }

    private func unknownRow(_ title: String) -> some View {
        telemetryRow(icon: "questionmark.circle", title: title, value: String(localized: "Unknown"), valueColor: .secondary)
    }

    private func telemetryRow(icon: String, title: String, value: String, valueColor: Color) -> some View {
        HStack {
            Label(title, systemImage: icon)
                .foregroundStyle(.primary)
            Spacer()
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(valueColor)
        }
    }

    private func powerText(onAC: Bool, percent: Int?) -> String {
        let pct = percent.map { "\($0)%" } ?? ""
        return onAC ? "AC \(pct)" : String(localized: "Battery \(pct)")
    }
}
