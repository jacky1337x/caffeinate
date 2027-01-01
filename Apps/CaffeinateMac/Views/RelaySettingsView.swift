import AppKit
import CaffeinateCore
import SwiftUI
import UniformTypeIdentifiers

struct RelaySettingsView: View {
    let appState: AppState
    let openPairing: () -> Void
    @State private var port = ""
    @State private var editing: Selection?
    @State private var removing: Selection?

    private struct Selection: Identifiable {
        let id = UUID()
        let peer: PairedPeer
        let route: AppState.RelayStatus?
    }

    private var validPort: Bool {
        port.isEmpty || (port.utf8.allSatisfy { (48...57).contains($0) } && (UInt16(port) ?? 0) >= 1024)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !appState.remoteStorageUnavailable { routes }
            relayInformation
            if !appState.remoteStorageUnavailable { privateNetwork }
        }
        .onAppear { port = appState.fixedPort.map(String.init) ?? "" }
        .sheet(item: $editing) { RelayEditor(appState: appState, peer: $0.peer, replacing: $0.route) }
        .alert(String(localized: "Remove this relay route?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { selection in
            Button(String(localized: "Remove Route"), role: .destructive) {
                guard let route = selection.route else { return }
                perform { try appState.removeRelay(route.id, for: selection.peer) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { selection in
            Text(verbatim: selection.peer.name + " · " + selection.peer.fingerprint + "\n" + (selection.route?.endpoint.absoluteString ?? "")
                 + "\n" + String(localized: "Direct pairing will remain available."))
        }
    }

    private var relayInformation: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(String(localized: "Built-in relay"), systemImage: "cloud")
                    .font(.headline)
                Text(verbatim: RelayConfiguration.hostedEndpoint)
                    .font(.callout.monospaced()).textSelection(.enabled)
            }
            Text(String(localized: "Private TestFlight relay. Requires a relay access token from the operator. Lost contact alerts are unavailable."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Link(destination: URL(string: "https://github.com/jacky1337x/caffeinate/tree/main/Services")!) {
                Label(String(localized: "Self-hosting guide on GitHub"), systemImage: "arrow.up.right.square")
            }
        }
    }

    private var privateNetwork: some View {
        GroupBox(String(localized: "Private Network")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(String(localized: "Direct TCP port"))
                    Spacer()
                    TextField(String(localized: "Automatic"), text: $port)
                        .frame(width: 106)
                    Button(String(localized: "Apply")) { appState.setFixedPort(UInt16(port)) }
                        .disabled(!validPort || (UInt16(port) == appState.fixedPort &&
                                                (!appState.lanServerEnabled || appState.listeningPort != nil)))
                }
                Text(String(localized: "Use 1024–65535 for a stable private address, or leave blank for Automatic. Applying restarts the direct listener and cancels pairing codes."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private var routes: some View {
        GroupBox(String(localized: "Relay Routes")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(String(localized: "Enable saved relay routes"), isOn: Binding(
                    get: { appState.relayEnabled }, set: { appState.setRelayEnabled($0) }
                ))
                .toggleStyle(MacPreferenceSwitch())
                .disabled(appState.relayRoutes.isEmpty && !appState.relayEnabled)
                if appState.pairedPeers.isEmpty {
                    HStack {
                        Text(String(localized: "Pair an iPhone over the local network before setting up its relay route."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(String(localized: "Pair iOS Devices"), action: openPairing).fixedSize()
                    }
                }
                if let notice = appState.heartbeats.warning {
                    HStack {
                        Text(notice).font(.callout).foregroundStyle(CaffeinateTheme.warningOrange)
                        Button(String(localized: "Clear")) { appState.heartbeats.warning = nil }
                    }
                }
                if !appState.pairedPeers.isEmpty {
                    Text(String(localized: "Each iPhone has independent relay routes. All enabled routes register in parallel. Set connection priority on the iPhone."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(appState.pairedPeers) { peer in
                    Divider()
                    peerRoutes(peer)
                }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { appState.lastErrorMessage = error.localizedDescription }
    }

    @ViewBuilder private func peerRoutes(_ peer: PairedPeer) -> some View {
        let saved = appState.relayRoutes[peer.id] ?? []
        let unavailable = appState.relayLoadFailures.contains(peer.id)
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: peer.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(verbatim: peer.fingerprint).font(.caption.monospaced()).lineLimit(1)
                    .foregroundStyle(.secondary).truncationMode(.middle)
            }
            Spacer()
            if unavailable {
                Button(String(localized: "Retry")) { appState.reloadRelays(for: peer) }
            } else {
                Button(saved.isEmpty ? String(localized: "Set Up Relay…") : String(localized: "Add Relay")) {
                    editing = Selection(peer: peer, route: nil)
                }
            }
        }
        if unavailable {
            Text(String(localized: "Couldn’t load relay routes. Check Keychain access and try again."))
                .font(.callout).foregroundStyle(CaffeinateTheme.warningOrange)
        } else if saved.isEmpty {
            Text(String(localized: "Set up a relay for this iPhone, then enable saved routes."))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(saved) { route in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Toggle(String(localized: "Enabled"), isOn: Binding(
                            get: { route.enabled },
                            set: { enabled in
                                perform { try appState.setRelayRouteEnabled(enabled, routeID: route.id, for: peer) }
                            }
                        ))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel(Text(verbatim: route.endpoint.absoluteString))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: route.endpoint.absoluteString)
                                .font(.callout.monospaced()).textSelection(.enabled)
                                .lineLimit(1).truncationMode(.middle).help(route.endpoint.absoluteString)
                            if appState.relayEnabled || !route.enabled {
                                Text(label(route.state)).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        routeActions(route, peer: peer, saved: saved)
                    }
                    if route.enabled && appState.relayEnabled &&
                        RelayConfiguration.endpointKey(for: route.endpoint.absoluteString) != RelayConfiguration.hostedEndpoint {
                        heartbeatControl(peer, routeID: route.id)
                    }
                }
                .padding(10).macGroupSurface()
            }
        }
    }

    @ViewBuilder private func routeActions(_ route: AppState.RelayStatus, peer: PairedPeer, saved: [AppState.RelayStatus]) -> some View {
        HStack(spacing: 6) {
            if case .failed = route.state, appState.relayEnabled, route.enabled {
                Button(String(localized: "Retry")) { appState.retryRelay(route.id, for: peer) }
            }
            if saved.count > 1 {
                Button { perform { try appState.moveRelay(route.id, up: true, for: peer) } } label: {
                    Label(String(localized: "Move Up"), systemImage: "chevron.up").labelStyle(.iconOnly)
                }
                .disabled(saved.first?.id == route.id)
                .help(String(localized: "Move Up"))
                Button { perform { try appState.moveRelay(route.id, up: false, for: peer) } } label: {
                    Label(String(localized: "Move Down"), systemImage: "chevron.down").labelStyle(.iconOnly)
                }
                .disabled(saved.last?.id == route.id)
                .help(String(localized: "Move Down"))
            }
            Button(String(localized: "Replace…")) { editing = Selection(peer: peer, route: route) }
            Button(role: .destructive) { removing = Selection(peer: peer, route: route) } label: {
                Label(String(localized: "Remove Route"), systemImage: "trash").labelStyle(.iconOnly)
            }
            .help(String(localized: "Remove Route"))
        }
        .controlSize(.small).fixedSize()
    }

    private func heartbeatControl(_ peer: PairedPeer, routeID: UUID) -> some View {
        let matching = appState.heartbeats.routeIDs[peer.id] == routeID
        let phase = matching ? appState.heartbeats.states[peer.id] : nil
        let otherActive = !matching && appState.heartbeats.states[peer.id]?.enabled == true
        return VStack(alignment: .leading, spacing: 5) {
            Toggle(String(localized: "Send heartbeats for lost contact alerts"), isOn: Binding(
                get: { phase?.enabled == true },
                set: { appState.setHeartbeat($0, for: peer, routeID: routeID) }
            ))
            .disabled(otherActive)
            Group {
                switch phase {
                case .checking:
                    Text(String(localized: "Checking the iPhone subscription…"))
                case .active:
                    Label(String(localized: "Heartbeat received · every minute"), systemImage: "checkmark.circle")
                        .foregroundStyle(CaffeinateTheme.secureGreen)
                case .retrying:
                    Text(String(localized: "Heartbeat not confirmed. Retrying in one minute."))
                        .foregroundStyle(CaffeinateTheme.warningOrange)
                case .stopped(let problem):
                    Text(problem).foregroundStyle(CaffeinateTheme.warningOrange)
                case nil:
                    Text(otherActive ? String(localized: "Turn off alerts on the other route first.")
                         : String(localized: "Requires a relay with alert support. Subscribe in Connection Settings on the iPhone first."))
                }
            }.font(.caption).foregroundStyle(.secondary)
            Text(String(localized: "The relay receives a heartbeat every minute. After three missed minutes, including when you quit, it can notify this iPhone. Turning this off cancels the subscription."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func label(_ state: RelayState) -> String {
        switch state {
        case .disabled: String(localized: "Disabled")
        case .connecting: String(localized: "Connecting to relay…")
        case .waiting: String(localized: "Registered · waiting for phone")
        case .connected: String(localized: "Phone authenticated over relay")
        case .retrying: String(localized: "Reconnecting to relay…")
        case .failed(let error): error.localizedDescription
        }
    }
}

struct RelayEditor: View {
    // Leave at least three pixels per module even for the longest setup code on a 1× display.
    static let setupCodeSize: CGFloat = 240

    let appState: AppState
    let peer: PairedPeer
    let original: AppState.RelayStatus?
    @Environment(\.dismiss) private var dismiss
    @State private var hosted: Bool
    @State private var endpoint: String
    @State private var token = ""
    @State private var secret = RelayConfiguration.generateSecret()
    @State private var revealed = false
    @State private var transferred = false
    @State private var setup: SetupCode?
    @State private var manual = false
    @State private var replacing = false
    @State private var problem: String?

    private struct SetupCode {
        let value: String
        let expiresAt: Date
    }

    init(appState: AppState, peer: PairedPeer, replacing route: AppState.RelayStatus? = nil) {
        self.appState = appState
        self.peer = peer
        self.original = route
        let saved = route?.endpoint.absoluteString
        let hasHosted = appState.relayRoutes[peer.id]?.contains {
            RelayConfiguration.endpointKey(for: $0.endpoint.absoluteString) == RelayConfiguration.hostedEndpoint
        } ?? false
        let builtIn = saved.map { RelayConfiguration.endpointKey(for: $0) == RelayConfiguration.hostedEndpoint } ?? !hasHosted
        _hosted = State(initialValue: builtIn)
        _endpoint = State(initialValue: builtIn ? "" : (saved ?? ""))
    }

    private var duplicateEndpoint: Bool {
        guard let key = RelayConfiguration.endpointKey(for: hosted ? RelayConfiguration.hostedEndpoint : endpoint) else { return false }
        return appState.relayRoutes[peer.id]?.contains {
            $0.id != original?.id && RelayConfiguration.endpointKey(for: $0.endpoint.absoluteString) == key
        } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Relay")).font(.title2.bold())
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: peer.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: peer.fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Picker(String(localized: "Relay"), selection: $hosted) {
                Text(String(localized: "Built-in relay")).tag(true)
                Text(String(localized: "Custom relay")).tag(false)
            }
            .pickerStyle(.segmented).labelsHidden()
            if hosted {
                Text(verbatim: RelayConfiguration.hostedEndpoint).font(.callout.monospaced())
            } else {
                TextField(String(localized: "Relay URL"), text: $endpoint,
                          prompt: Text(verbatim: "wss://relay.example.com/v1/relay"))
            }
            HStack {
                SecureField(String(localized: "Relay access token"), text: $token).privacySensitive()
                if hosted { importButton }
            }
            if hosted && setup == nil {
                Text(String(localized: "Choose a private JSON file containing only CAFFEINATE_RELAY_TOKEN."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if duplicateEndpoint {
                Text(String(localized: "Enter a different relay URL for each route."))
                    .foregroundStyle(CaffeinateTheme.warningOrange)
            } else if hosted { hostedTransfer } else { customTransfer }
            Toggle(hosted ? String(localized: "I’ve imported the setup code on this iPhone.")
                          : String(localized: "I’ve transferred the secret to this phone."), isOn: $transferred)
                .disabled(!transferred && (hosted ? setup == nil : !revealed))
            if let problem { Text(problem).foregroundStyle(CaffeinateTheme.lockCrimson) }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    if original != nil { replacing = true }
                    else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(duplicateEndpoint || !transferred || token.isEmpty || (!hosted && endpoint.isEmpty))
            }
        }
        .padding(22).frame(width: 510)
        .onChange(of: hosted) {
            token = ""
            endpoint = ""
            resetTransfer()
        }
        .onChange(of: token) { resetTransfer() }
        .onChange(of: endpoint) { resetTransfer() }
        .onChange(of: appState.pairedPeers) {
            if !appState.pairedPeers.contains(where: { $0.id == peer.id && $0.identityPublicKey == peer.identityPublicKey }) {
                dismiss()
            }
        }
        .onDisappear {
            token = ""
            secret = ""
            setup = nil
        }
        .alert(String(localized: "Replace this relay route?"), isPresented: $replacing) {
            Button(String(localized: "Replace"), role: .destructive) { save() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Replacing this route disconnects the previous channel and stops its alerts."))
        }
    }

    private var tokenFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/caffeinate/relay/caff.o.ke.json")
    }

    private var importButton: some View {
        Menu {
            Button(String(localized: "Choose File…")) { chooseTokenFile() }
        } label: {
            Text(String(localized: "Import Token…"))
        } primaryAction: {
            if FileManager.default.fileExists(atPath: tokenFile.path) { importToken(from: tokenFile) }
            else { chooseTokenFile() }
        }
        .fixedSize()
        .help(tokenFile.lastPathComponent)
    }

    private func chooseTokenFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = tokenFile.deletingLastPathComponent()
        panel.resolvesAliases = false
        panel.message = String(localized: "Choose a private JSON file containing only CAFFEINATE_RELAY_TOKEN.")
        if panel.runModal() == .OK, let url = panel.url { importToken(from: url) }
    }

    private func importToken(from url: URL) {
        do {
            token = try AppState.importHostedRelayToken(from: url)
            problem = nil
        } catch {
            problem = String(localized: "Couldn’t import the relay token. Check the file format and permissions.")
        }
    }

    @ViewBuilder private var hostedTransfer: some View {
        if let setup {
            HStack(alignment: .top, spacing: 14) {
                QRCodeView(payload: setup.value, size: Self.setupCodeSize).privacySensitive()
                VStack(alignment: .leading, spacing: 9) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(String(localized: "Expires in \(DurationFormatter.formatRemaining(until: setup.expiresAt, now: context.date))"))
                            .font(.callout.monospacedDigit())
                    }
                    HStack {
                        Button(String(localized: "Refresh Code")) { revealHostedCode() }
                        Button(String(localized: "Hide Code")) { hideHostedCode() }
                    }.controlSize(.small)
                    DisclosureGroup(String(localized: "Manual setup code"), isExpanded: $manual) {
                        ScrollView {
                            Text(verbatim: setup.value)
                                .font(.caption.monospaced()).textSelection(.enabled).privacySensitive()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(height: 116)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: setup.expiresAt) {
                let interval = max(0, setup.expiresAt.timeIntervalSinceNow)
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                if self.setup?.expiresAt == setup.expiresAt { hideHostedCode() }
            }
        } else {
            Button { revealHostedCode() } label: {
                Label(String(localized: "Show Setup Code"), systemImage: "qrcode")
            }
            .disabled(token.isEmpty)
        }
        Text(String(localized: "Scan this private code in Connection Settings on the paired iPhone or paste the manual code. It expires in five minutes."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var customTransfer: some View {
        Text(String(localized: "In Connection Settings on the iPhone, enter the same relay URL, access token and route secret."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Toggle(String(localized: "Show new route secret"), isOn: $revealed)
        if revealed {
            Text(verbatim: secret).textSelection(.enabled).font(.body.monospaced()).privacySensitive()
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(String(localized: "Transfer this secret privately to the paired phone before saving. It will not be shown again. Replacing a route disconnects its previous channel."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func resetTransfer() {
        problem = nil
        revealed = false
        transferred = false
        secret = RelayConfiguration.generateSecret()
        hideHostedCode()
    }

    private func hideHostedCode() {
        setup = nil
        manual = false
    }

    private func revealHostedCode() {
        hideHostedCode()
        transferred = false
        problem = nil
        do {
            let config = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint, token: token, secret: secret)
            let now = Date()
            let value = try appState.hostedRelaySetupCode(config, for: peer, now: now)
            setup = SetupCode(value: value, expiresAt: now.addingTimeInterval(300))
        } catch { problem = error.localizedDescription }
    }

    private func save() {
        guard transferred, !duplicateEndpoint else { return }
        do {
            let config = try RelayConfiguration(endpoint: hosted ? RelayConfiguration.hostedEndpoint : endpoint,
                                                 token: token, secret: secret)
            guard config.isHosted == hosted else {
                problem = String(localized: "Use the built-in relay option for this address.")
                return
            }
            if let original {
                try appState.replaceRelay(original.id, with: config, for: peer)
            } else {
                try appState.addRelay(config, for: peer)
            }
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
