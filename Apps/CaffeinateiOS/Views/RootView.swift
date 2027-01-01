import SwiftUI
import CaffeinateCore

/// Root iOS navigation shell switching cleanly between the live Mac control deck
/// and the LAN discovery / pairing hub.
struct RootView: View {
    @Bindable var store: RemoteStore
    @State private var showingPairingSheet = false
    @State private var showingPairedDevices = false
    @State private var showingDiagnostics = false
    @State private var editingRoutes: PairedPeer?

    var body: some View {
        NavigationStack {
            Group {
                if let peer = store.connectedPeer {
                    MacControlView(
                        store: store,
                        peer: peer,
                        onShowDevices: { showingPairedDevices = true }
                    )
                } else {
                    discoveryView
                }
            }
            .navigationTitle(store.connectedPeer?.name ?? "Caffeinate")
            .navigationBarTitleDisplayMode(store.connectedPeer == nil ? .large : .inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if store.connectedPeer != nil {
                        Button {
                            store.disconnect()
                        } label: {
                            Label(String(localized: "Switch Mac"), systemImage: "chevron.left")
                        }
                        .accessibilityIdentifier("mac.switch")
                    } else if !store.pairedPeers.isEmpty {
                        Button {
                            showingPairedDevices = true
                        } label: {
                            Image(systemName: "key.horizontal")
                        }
                        .accessibilityLabel(String(localized: "Paired Devices and Keys"))
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingDiagnostics = true
                    } label: {
                        Label(String(localized: "Diagnostic Logs"), systemImage: "doc.text.magnifyingglass")
                    }
                    .accessibilityIdentifier("diagnostics.open")
                    Button {
                        showingPairingSheet = true
                    } label: {
                        Label(String(localized: "Scan Code"), systemImage: "qrcode.viewfinder")
                    }
                }
            }
            .sheet(isPresented: $showingPairingSheet) {
                PairingView(store: store)
            }
            .sheet(isPresented: $showingDiagnostics) {
                PhoneDiagnosticsView(log: store.diagnostics)
            }
            .sheet(item: $editingRoutes) { peer in
                NavigationStack {
                    ConnectionSettingsView(store: store, peer: peer)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(String(localized: "Cancel")) { editingRoutes = nil }
                            }
                        }
                }
            }
            .sheet(isPresented: $showingPairedDevices) {
                PairedDevicesView(store: store)
            }
            .alert(String(localized: "Lost Contact Alerts"), isPresented: Binding(
                get: { store.contactAlerts.cleanupWarning != nil },
                set: { if !$0 { store.contactAlerts.cleanupWarning = nil } }
            )) {
                Button(String(localized: "OK")) { store.contactAlerts.cleanupWarning = nil }
            } message: {
                Text(store.contactAlerts.cleanupWarning ?? "")
            }
        }
    }

    private var discoveryView: some View {
        List {
            if let err = store.errorMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(CaffeinateTheme.lockCrimson)
                        Text(err)
                            .font(.subheadline)
                        Spacer()
                        Button(String(localized: "Clear")) { store.errorMessage = nil }
                            .font(.caption)
                    }
                }
            }

            if let report = store.lastReport {
                LastReportSection(report: report, store: store)
            }

            if case .connecting = store.connectionState {
                connectingRow(String(localized: "Connecting via \(store.currentRoute?.label ?? RemoteRoute.automatic.label)…"))
            } else if case .handshaking = store.connectionState {
                connectingRow(String(localized: "Establishing an encrypted connection…"))
            } else if store.retrying {
                connectingRow(String(localized: "Waiting to reconnect…"))
            }

            if !store.pairedPeers.isEmpty {
                Section(String(localized: "Paired Macs")) {
                    ForEach(store.pairedPeers) { peer in
                        workstationRow(peer)
                        .swipeActions(edge: .leading) {
                            Button {
                                editingRoutes = peer
                            } label: {
                                Label(String(localized: "Connection Settings"), systemImage: "network")
                            }
                            .tint(CaffeinateTheme.shieldIndigo)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(String(localized: "Unpair"), role: .destructive) {
                                store.removePeer(peer)
                            }
                        }
                    }
                }
            }

            Section {
                if store.discoveredHosts.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(String(localized: "Looking for Macs on the local network using Bonjour…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(store.discoveredHosts) { host in
                        let paired = host.deviceId.flatMap { id in
                            store.pairedPeers.first(where: { $0.id == id })
                        }
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer")
                                .foregroundStyle(CaffeinateTheme.shieldIndigo)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.serviceName)
                                    .font(.body.weight(.medium))
                                if let fp = host.fingerprint {
                                    Text(String(localized: "Fingerprint \(fp)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let paired {
                                Button(String(localized: "Connect")) {
                                    Task { await store.connect(to: paired) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button(String(localized: "Pair")) {
                                    showingPairingSheet = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            } header: {
                Text(String(localized: "Nearby Macs"))
            }

            if store.pairedPeers.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 36, weight: .medium))
                            .foregroundStyle(CaffeinateTheme.shieldIndigo)
                        Text(String(localized: "Pair Your Mac"))
                            .font(.headline)
                        Text(String(localized: "In the Caffeinate dashboard on your Mac, choose Pair iOS Devices, then Generate Pairing Code. Tap below to scan and connect securely."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            showingPairingSheet = true
                        } label: {
                            Label(String(localized: "Scan Mac Pairing Code"), systemImage: "qrcode.viewfinder")
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(CaffeinateTheme.shieldIndigo)
                        .controlSize(.large)
                    }
                    .padding(.vertical, 12)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            store.startBrowsing()
        }
    }

    private func workstationRow(_ peer: PairedPeer) -> some View {
        let nearby = store.isPeerDiscovered(peer)
        return HStack(spacing: 10) {
            Button {
                Task { await store.connect(to: peer) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer")
                        .font(.title3)
                        .foregroundStyle(nearby ? CaffeinateTheme.secureGreen : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(peer.name).font(.body.weight(.medium))
                        Text(nearby ? String(localized: "On the local network") : String(localized: "Not found nearby"))
                            .font(.caption)
                            .foregroundStyle(nearby ? CaffeinateTheme.secureGreen : .secondary)
                        Text(verbatim: peer.fingerprint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "E2EE fingerprint \(peer.fingerprint)"))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(String(localized: "Connect"))
            Button { editingRoutes = peer } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "Connection Settings"))
            .accessibilityValue(peer.name)
        }
    }

    private func connectingRow(_ text: String) -> some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                Text(text)
                    .font(.subheadline)
                Spacer()
                Button(String(localized: "Cancel")) { store.disconnect() }
                    .font(.caption)
            }
        }
    }
}

/// Historical values are always secondary and never share live controls.
struct LastReportSection: View {
    let report: RemoteStatus.LastReport
    let store: RemoteStore

    var body: some View {
        Section {
            if store.lockResultUnknown {
                Label(String(localized: "Lock status unknown. Check your Mac."), systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.subheadline)
                    .foregroundStyle(CaffeinateTheme.warningOrange)
            }
            if store.displayResultUnknown {
                Label(String(localized: "Display change unconfirmed. Refresh the Mac’s status before trying again."),
                      systemImage: "questionmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(CaffeinateTheme.warningOrange)
            }
            Label(String(localized: "Current status unknown. Showing the last report from this Mac."),
                  systemImage: "clock.arrow.circlepath")
                .font(.subheadline)
                .foregroundStyle(CaffeinateTheme.warningOrange)
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(String(localized: "Last sync · \(report.hostName)"),
                               value: report.receivedAt.formatted(date: .abbreviated, time: .standard))
                LabeledContent(String(localized: "Awake Mode"), value: report.awakeMode.displayName)
                LabeledContent(String(localized: "Screen Lock"),
                               value: report.wasLocked.map { $0 ? String(localized: "Locked") : String(localized: "Unlocked") }
                                   ?? String(localized: "Unknown"))
                LabeledContent(String(localized: "Keep-alive Display"), value: report.virtualDisplay)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if let peer = store.reconnectPeer {
                Button(String(localized: "Reconnect")) {
                    Task { await store.connect(to: peer) }
                }
            }
        }
    }
}
