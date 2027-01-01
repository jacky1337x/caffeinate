import AppKit
import SwiftUI
import CaffeinateCore

enum DashboardSection: String, CaseIterable, Identifiable {
    case overview
    case displays
    case clamshell
    case monitoring
    case automation
    case pairing
    case relay
    case settings

    var displayName: String {
        switch self {
        case .overview: return String(localized: "Overview")
        case .displays: return String(localized: "Virtual Displays")
        case .monitoring: return String(localized: "Monitoring")
        case .clamshell: return String(localized: "Shield & Diagnostics")
        case .automation: return String(localized: "Automation")
        case .pairing: return String(localized: "Pair iOS Devices")
        case .relay: return String(localized: "Network & Relay")
        case .settings: return String(localized: "Settings")
        }
    }

    var id: String { rawValue }

    var tint: Color {
        switch self {
        case .overview: .blue
        case .displays: .indigo
        case .monitoring: .teal
        case .clamshell: .green
        case .automation: .orange
        case .pairing: .blue
        case .relay: .indigo
        case .settings: .gray
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .displays: return "display.2"
        case .monitoring: return "waveform.path.ecg"
        case .clamshell: return "shield.lefthalf.filled"
        case .automation: return "bolt.fill"
        case .pairing: return "iphone.radiowaves.left.and.right"
        case .relay: return "network"
        case .settings: return "gearshape"
        }
    }
}

/// Main macOS Dashboard window hosted inside `MainWindowController`.
struct DashboardWindowView: View {
    @Bindable var appState: AppState
    @State private var selection: DashboardSection
    @State private var draft: WorkspaceLayout?
    @State private var settingsPane: SettingsPane = .general
    @State private var hoveredDestination: DashboardSection?
    @State private var spacious = false
    @FocusState private var focusedDestination: DashboardSection?
    private let order = DashboardSection.allCases

    init(appState: AppState, section: DashboardSection = .overview) {
        self.appState = appState
        _selection = State(initialValue: section)
    }

    private enum SettingsPane: String, CaseIterable {
        case general, permissions, tools
        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .permissions: String(localized: "Permissions & Access")
            case .tools: String(localized: "Configuration & CLI")
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 222, max: 278)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let issue = appState.sleepError {
                        HStack {
                            MacNoticeLabel(issue, tint: CaffeinateTheme.lockCrimson)
                            Spacer()
                            Button(String(localized: "Retry")) { appState.retrySleepChange() }
                        }
                    }
                    if selection != .settings, let problem = appState.configuration?.problem {
                        HStack {
                            MacNoticeLabel(problem)
                            Spacer()
                            Button(String(localized: "Settings")) { settingsPane = .tools; selection = .settings }
                        }
                    }
                    if let issue = appState.assertionError {
                        MacNoticeLabel(issue)
                    }
                    if let issue = appState.displayError {
                        HStack {
                            MacNoticeLabel(issue)
                            Spacer()
                            Button(String(localized: "Retry Connection")) { appState.retryDisplay() }
                        }
                    }
                    if let issue = appState.trustWarning {
                        HStack {
                            MacNoticeLabel(issue, symbol: "key.slash")
                            if appState.needsTrustRetry {
                                Spacer()
                                Button(String(localized: "Retry")) { appState.retryRevocations() }
                            }
                        }
                    }
                    if let error = appState.lastErrorMessage {
                        noticeBanner(text: error, tint: CaffeinateTheme.lockCrimson, symbol: "exclamationmark.triangle.fill")
                    } else if let recovery = appState.recoveryNotice {
                        noticeBanner(text: recovery, tint: CaffeinateTheme.warningOrange, symbol: "clock", dismissible: false)
                    } else if let notice = appState.statusNotice {
                        noticeBanner(text: notice, tint: CaffeinateTheme.secureGreen, symbol: "checkmark.circle.fill")
                    }

                    if selection != .monitoring, let first = appState.activity.alerts.first(where: { !$0.isPowerAlert }) {
                        HStack {
                            MacNoticeLabel(first.title)
                            Spacer()
                            Button(String(localized: "Review Alerts")) { selection = .monitoring }
                        }
                    }
                    switch selection {
                    case .monitoring:
                        MonitoringView(appState: appState)
                    case .overview:
                        overviewContent
                    case .displays:
                        WorkDisplaysView(appState: appState, openShield: { selection = .clamshell })
                    case .clamshell:
                        clamshellContent
                    case .automation:
                        AutomationView(appState: appState)
                    case .pairing:
                        if !appState.remoteStorageUnavailable { pairingContent }
                    case .relay:
                        RelaySettingsView(appState: appState, openPairing: { selection = .pairing })
                    case .settings:
                        settingsContent
                    }
                }
                .groupBoxStyle(MacSettingsGroupStyle())
                .frame(maxWidth: selection == .overview ? 1060 : 920, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, selection == .overview && !spacious ? 14 : 22)
                .padding(.bottom, 30)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .id(selection)
            .onGeometryChange(for: Bool.self) { viewport in
                viewport.size.width >= 800 && viewport.size.height >= 800
            } action: { spacious = $0 }
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(selection.displayName)
            .toolbar {
                if selection == .overview, draft == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button { draft = appState.layouts.dashboard } label: {
                            Label(String(localized: "Edit Layout"), systemImage: "slider.horizontal.3")
                        }
                        .help(String(localized: "Edit Layout"))
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { appState.lockScreen() } label: {
                        Label(appState.isLockPending ? String(localized: "Lock Pending") : String(localized: "Lock Mac"),
                              systemImage: appState.isLockPending ? "clock" : "lock")
                    }
                    .help(String(localized: "Lock Mac"))
                    .disabled(appState.isLockPending || (appState.telemetry.lockStateKnown && appState.telemetry.isScreenLocked))
                }
            }
        }
        .onChange(of: selection) { draft = nil }
        .onDisappear { draft = nil }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 41, height: 41).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Caffeinate").font(.title3.weight(.semibold))
                    Text(appState.hostName).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(appState.hostName)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(order) { item in
                    if item == .automation {
                        Divider().padding(.horizontal, 9).padding(.vertical, 9)
                    }
                    destination(item)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Spacer(minLength: 0)
            HStack(spacing: 9) {
                Image(systemName: "laptopcomputer").font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.modelIdentifier).font(.callout.weight(.medium))
                    Text(verbatim: "macOS " + appState.osVersion).font(.caption).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(18)
            .accessibilityElement(children: .combine)
        }
        .background(Color.primary.opacity(0.046))
        .background(.bar)
        .onMoveCommand { direction in
            guard let index = order.firstIndex(of: focusedDestination ?? selection) else { return }
            let target = index + (direction == .up ? -1 : direction == .down ? 1 : 0)
            guard target != index, order.indices.contains(target) else { return }
            selection = order[target]
            focusedDestination = selection
        }
    }

    private func destination(_ item: DashboardSection) -> some View {
        let selected = selection == item
        let hover = hoveredDestination == item
        return Button { selection = item } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? item.tint : .white)
                    .frame(width: 23, height: 23)
                    .background((selected ? Color.white : item.tint).gradient,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text(item.displayName)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .lineLimit(2)
                Spacer(minLength: 0)
                if item == .monitoring, !appState.activity.alerts.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(selected ? Color.white : .orange)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 37)
            .foregroundStyle(selected ? Color.white : .primary)
            .background(selected ? Color(nsColor: .controlAccentColor) : Color.primary.opacity(hover ? 0.065 : 0),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(item == .settings ? KeyboardShortcut(",", modifiers: .command) : nil)
        .focused($focusedDestination, equals: item)
        .onHover { inside in
            if inside { hoveredDestination = item }
            else if hoveredDestination == item { hoveredDestination = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: spacious ? 26 : 20) {
            DisplayOverview(appState: appState, openDisplays: { selection = .displays },
                            arrangementHeight: spacious ? 228 : 144)

            MacObservationStrip(power: powerDescription,
                                onAC: appState.telemetry.powerSourceKnown ? appState.telemetry.isOnACPower : nil,
                                lid: appState.telemetry.lidStateKnown
                                    ? (appState.telemetry.isClamshellClosed ? String(localized: "Closed") : String(localized: "Open"))
                                    : String(localized: "Unknown"),
                                lock: lockDescription,
                                locked: appState.telemetry.lockStateKnown ? appState.telemetry.isScreenLocked : nil)

            SessionControls(mode: appState.awakeMode, strategy: appState.clamshellStrategy,
                            keeper: appState.virtualDisplayStatus, rule: appState.ruleSources["mode"],
                            deadline: appState.expiresAt,
                            afterTimer: appState.configuration?.preferences == nil ? nil : appState.modeAfterTimer,
                            displayOn: appState.keepDisplayAwake,
                            setMode: { appState.setAwakeMode($0) },
                            setDuration: { appState.setDuration($0) },
                            cancel: { appState.cancelTimer() },
                            setDisplay: { appState.setKeepDisplayAwake($0) },
                            setStrategy: { appState.setClamshellStrategy($0) })
                .controlSize(spacious ? .large : .regular)

            if draft != nil {
                WorkspaceEditorBar(layouts: appState.layouts, draft: $draft)
            }
            WorkspaceModulesView(appState: appState, saved: appState.layouts.dashboard, draft: $draft,
                                 openDevices: { selection = .pairing }, spacious: spacious) { module in
                if module == .power { powerDetails }
            }
        }
    }

    private var powerDetails: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: spacious ? 12 : 9) {
            statusRow(String(localized: "Prevent display sleep (-d)"), active: appState.isDisplayAssertionActive, activeText: String(localized: "Active"), inactiveText: String(localized: "Off"))
            statusRow(String(localized: "Prevent idle sleep (-i)"), active: appState.isIdleAssertionActive, activeText: String(localized: "Active"), inactiveText: String(localized: "Off"))
            statusRow(
                String(localized: "Prevent system sleep on AC"),
                active: appState.isSystemAssertionActive,
                activeText: String(localized: "Active"),
                inactiveText: String(localized: "Off")
            )
            statusRow(
                String(localized: "Virtual display (CGVirtualDisplay)"),
                active: appState.isVirtualDisplayActive,
                activeText: appState.virtualDisplayStatus,
                inactiveText: appState.virtualDisplayStatus
            )
            statusRow(
                String(localized: "System sleep (pmset)"),
                active: appState.telemetry.systemSleepDisabled == true,
                activeText: appState.sleepStatus,
                inactiveText: appState.sleepStatus
            )
        }
    }

    // MARK: - Clamshell & Diagnostics

    private var clamshellContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Clamshell Shield and Display Diagnostics"))
                    .font(.title2.weight(.semibold))
                Text(String(localized: "The status shows whether the virtual display is online. Sleep with the lid closed depends on your Mac and macOS."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            PowerDiagnosticsView(appState: appState)

            GroupBox(String(localized: "Clamshell Strategy")) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(String(localized: "Administrator strategies last for this session only. Sleep is restored if power is lost or the app stops responding."))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(ClamshellStrategy.allCases) { strategy in
                        let isSelected = appState.clamshellStrategy == strategy
                        Button {
                            appState.setClamshellStrategy(strategy)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(isSelected ? CaffeinateTheme.shieldIndigo : .secondary)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(strategy.displayName)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(strategy.detailDescription)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Disable System Sleep")).font(.subheadline.weight(.medium))
                            Text(appState.isChangingSleep ? String(localized: "Waiting for macOS…") : appState.sleepStatus)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if appState.canRestoreSystemSleep {
                            Button(String(localized: "Restore System Sleep")) { appState.restoreSystemSleep() }
                                .disabled(appState.isChangingSleep)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(String(localized: "Online Displays")) {
                VStack(alignment: .leading, spacing: 8) {
                    if !appState.telemetry.displayListKnown {
                        MacNoticeLabel(String(localized: "Display list unavailable"))
                    } else if appState.telemetry.displays.isEmpty {
                        Text(String(localized: "No displays detected"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.telemetry.displays) { display in
                            HStack {
                                Image(systemName: display.isVirtual ? "rectangle.dashed.badge.record" : (display.isBuiltin ? "laptopcomputer" : "display"))
                                    .foregroundStyle(display.isVirtual ? CaffeinateTheme.shieldIndigo : .primary)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(appState.screenName(display))
                                            .font(.body.weight(.medium))
                                        if display.isMain {
                                            tagBadge(String(localized: "Main"), tint: CaffeinateTheme.shieldIndigo)
                                        }
                                        if display.isVirtual {
                                            tagBadge(String(localized: "Virtual display"), tint: CaffeinateTheme.secureGreen)
                                        }
                                    }
                                    Text(String(localized: "Display ID #\(String(display.id)) · \(display.resolutionText)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            if display.id != appState.telemetry.displays.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(String(localized: "Power and Display History")) {
                VStack(alignment: .leading, spacing: 8) {
                    if appState.recentEvents.isEmpty {
                        Text(String(localized: "Display, lock, power, and remote control events will appear here."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.recentEvents.prefix(20)) { event in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: CaffeinateTheme.eventSymbol(for: event.kind))
                                    .foregroundStyle(CaffeinateTheme.eventTint(for: event.kind))
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(event.title)
                                            .font(.subheadline.weight(.medium))
                                        Spacer()
                                        Text(event.timestamp, format: .dateTime.hour().minute().second())
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(event.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if event.id != appState.recentEvents.prefix(20).last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: - iOS LAN E2EE Pairing

    private var pairingContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            GroupBox(String(localized: "Pair an iOS Device")) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(String(localized: "Enable encrypted local connections (Bonjour _caffeinate._tcp)"),
                           isOn: Binding(get: { appState.lanServerEnabled }, set: { appState.setLANServerEnabled($0) }))
                        .toggleStyle(MacPreferenceSwitch())
                    if appState.lanServerEnabled && appState.relayEnabled {
                        Text(String(localized: "Paired iPhones can use caff.o.ke when direct connections fail. You can turn this off in Network & Relay."))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !appState.lanServerEnabled {
                        Text(String(localized: "Turn on local connections to pair your iPhone. Both devices must be on the same network."))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let uri = appState.activePairingURI, let payload = appState.activePairingPayload {
                        Divider()
                        HStack(alignment: .top, spacing: 18) {
                            QRCodeView(payload: uri, size: 184)

                            VStack(alignment: .leading, spacing: 10) {
                                Text(String(localized: "Scan with Caffeinate on your iPhone"))
                                    .font(.headline)
                                Text(String(localized: "This code contains your Mac’s Ed25519 public key and a one-time secret. It expires in five minutes or after pairing."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    Text(String(localized: "Expires in \(DurationFormatter.formatRemaining(until: payload.expiresAt, now: context.date))"))
                                }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)

                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 8) { pairingActions(uri) }.fixedSize()
                                    VStack(alignment: .leading, spacing: 8) { pairingActions(uri) }
                                }
                            }
                        }
                    } else {
                        Divider()
                        VStack(alignment: .leading, spacing: 10) {
                            Text(String(localized: "Create a one-time pairing code"))
                                .font(.headline)
                            Text(String(localized: "Outside a pairing session, only trusted devices can connect."))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button {
                                appState.generatePairingCode()
                            } label: {
                                Label(String(localized: "Generate Pairing Code"), systemImage: "qrcode")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(appState.listeningPort == nil)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(String(localized: "Trusted iOS Devices")) {
                VStack(alignment: .leading, spacing: 10) {
                    if appState.pairedPeers.isEmpty {
                        Text(appState.activePairingURI == nil ? String(localized: "No paired devices yet.")
                             : String(localized: "No paired devices yet. Scan the code above to pair your first device."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.pairedPeers) { peer in
                            let isOnline = appState.connectedPeers.contains(where: { $0.id == peer.id })
                            HStack {
                                Image(systemName: "iphone")
                                    .foregroundStyle(isOnline ? CaffeinateTheme.secureGreen : .secondary)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(peer.name)
                                            .font(.body.weight(.medium))
                                        tagBadge(isOnline ? String(localized: "Online · E2EE") : String(localized: "Offline"), tint: isOnline ? CaffeinateTheme.secureGreen : .secondary)
                                    }
                                    Text(String(localized: "Public key fingerprint: \(peer.fingerprint)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(String(localized: "Revoke Trust"), role: .destructive) {
                                    appState.revokePairedPeer(peer)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if peer.id != appState.pairedPeers.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .padding(8)
            }

            Button { selection = .relay } label: {
                Label(String(localized: "Go to Network & Relay"), systemImage: DashboardSection.relay.symbol)
            }
            .buttonStyle(.link)

            GroupBox(String(localized: "Local Network Service")) {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                    GridRow {
                        infoCell(String(localized: "Listener"), value: appState.listeningPort.map { String(localized: "Online · Port \(String($0))") } ?? (appState.lanServerEnabled ? String(localized: "Starting…") : String(localized: "Stopped")))
                        infoCell(String(localized: "Local address"), value: appState.lanIPAddress ?? String(localized: "No local IPv4 address"))
                        infoCell(String(localized: "Bonjour service"), value: LANConstants.bonjourServiceType)
                    }
                    GridRow {
                        infoCell(String(localized: "Mac Ed25519 fingerprint"), value: appState.localFingerprint, monospaced: true)
                        infoCell(String(localized: "Connected iOS devices"), value: String(localized: "device.count", defaultValue: "\(String(appState.connectedPeers.count))"))
                        infoCell(String(localized: "Paired devices"), value: String(localized: "device.count", defaultValue: "\(String(appState.pairedPeers.count))"))
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "End-to-End Encrypted Connections"))
                    .font(.headline)
                Text(String(localized: "Only paired devices can control this Mac. Connections use pinned Ed25519 keys, X25519 key agreement, and ChaCha20-Poly1305 encryption."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        }
    }

    @ViewBuilder private func pairingActions(_ uri: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(uri, forType: .string)
            appState.statusNotice = String(localized: "Pairing code copied")
        } label: {
            Label(String(localized: "Copy Pairing Code"), systemImage: "doc.on.doc")
        }
        .buttonStyle(.bordered)

        Button(String(localized: "Generate New Code")) {
            appState.generatePairingCode()
        }
        .buttonStyle(.bordered)

        Button(String(localized: "Cancel")) {
            appState.cancelPairingCode()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    // MARK: - Settings

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            Picker(String(localized: "Settings"), selection: $settingsPane) {
                ForEach(SettingsPane.allCases, id: \.self) { pane in
                    Text(pane.title).tag(pane)
                }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
            switch settingsPane {
            case .general:
                StartupSettingsView(settings: appState.startup)
                powerPreferences
            case .permissions:
                AccessSettingsView(appState: appState)
                MonitoringOptions(appState: appState)
            case .tools:
                if let session = appState.configuration {
                    ConfigurationView(appState: appState, session: session)
                }
            }
        }
        .toggleStyle(MacPreferenceSwitch())
    }

    private var powerPreferences: some View {
        VStack(alignment: .leading, spacing: 20) {
            GroupBox(String(localized: "Battery Protection")) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: Binding(
                        get: { appState.autoRevertOnBattery },
                        set: { appState.setAutoRevertOnBattery($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Pause clamshell protection on battery (recommended)"))
                                .font(.body.weight(.medium))
                            Text(String(localized: "Pause virtual displays when unplugged. This protection is always on when a strategy changes system sleep."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(appState.clamshellStrategy.usesSystemDisableSleep)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox(String(localized: "Local Remote Control")) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: Binding(
                        get: { appState.lanServerEnabled },
                        set: { appState.setLANServerEnabled($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Enable encrypted local connections (Bonjour _caffeinate._tcp)"))
                                .font(.body.weight(.medium))
                            Text(String(localized: "Allow paired iOS devices on the local network to check status, change modes, and lock your Mac."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Shared Helpers

    private func noticeBanner(text: String, tint: Color, symbol: String, dismissible: Bool = true) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(text)
                .font(.subheadline)
            Spacer()
            if dismissible {
                Button {
                    if appState.lastErrorMessage != nil { appState.lastErrorMessage = nil }
                    else { appState.statusNotice = nil }
                } label: {
                    Label(String(localized: "Close"), systemImage: "xmark")
                        .labelStyle(.iconOnly).font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
    }

    private func statusRow(_ label: String, active: Bool, activeText: String, inactiveText: String) -> some View {
        GridRow {
            Text(label)
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(spacious ? .body : .subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Circle()
                    .fill(active ? CaffeinateTheme.secureGreen : Color.secondary.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(active ? activeText : inactiveText)
                    .font((spacious ? Font.body : .subheadline).weight(active ? .medium : .regular))
                    .foregroundStyle(active ? .primary : .secondary)
            }
            .gridColumnAlignment(.trailing)
        }
    }

    private func infoCell(_ title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .subheadline.monospaced() : .subheadline.weight(.medium))
                .textSelection(.enabled)
        }
    }

    private func tagBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private var lockDescription: String {
        guard appState.telemetry.lockStateKnown else { return String(localized: "Unknown") }
        if appState.telemetry.isScreenLocked { return String(localized: "Locked") }
        return String(localized: "Unlocked · Idle for \(DurationFormatter.formatIdle(seconds: appState.telemetry.idleSeconds))")
    }

    private var powerDescription: String {
        guard appState.telemetry.powerSourceKnown else { return String(localized: "Unknown") }
        guard let percent = appState.telemetry.batteryPercent else {
            return appState.telemetry.isOnACPower ? String(localized: "Power adapter") : String(localized: "Battery")
        }
        let pct = "\(percent)%"
        if appState.telemetry.isOnACPower {
            return appState.telemetry.isCharging ? String(localized: "Charging (\(pct))") : String(localized: "Power adapter (\(pct))")
        }
        return String(localized: "On battery (\(pct))")
    }
}
