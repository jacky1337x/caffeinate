import CaffeinateCore
import SwiftUI

/// The route and its credentials belong to the selected, already-paired Mac.
struct ConnectionSettingsView: View {
    let store: RemoteStore
    let peer: PairedPeer
    @Environment(\.dismiss) private var dismiss
    @State private var draft = RemoteRouteDraft()
    @State private var loaded = false
    @State private var savedAlertRoute: UUID?
    @State private var expandedRelay: UUID?
    @State private var scanningRelay: UUID?
    @State private var removal: Removal?
    @State private var errorMessage: String?

    private enum Removal {
        case all
        case route(UUID)
        var title: String {
            switch self {
            case .all: String(localized: "Remove all saved relays?")
            case .route: String(localized: "Remove this relay route?")
            }
        }
    }

    private var alertRoute: PhoneRelayDraft? {
        guard draft.usesRelay else { return nil }
        if let subscription = store.contactAlerts.subscriptionEndpoint(peer) {
            return draft.relays.first { $0.enabled && !$0.hosted && $0.savedEndpoint == subscription }
        }
        let first = draft.relays.first { $0.enabled && !$0.hosted }
        return first?.id == savedAlertRoute ? first : nil
    }

    var body: some View {
        Form {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.subheadline)
            }

            if loaded {
                Section {
                    Picker(String(localized: "Connection Route"), selection: $draft.mode) {
                        ForEach(RemoteRoute.allCases) { route in
                            Label(route.label, systemImage: route.icon).tag(route)
                        }
                    }
                    .pickerStyle(.inline)
                } header: {
                    Text(peer.name)
                } footer: {
                    if draft.mode == .automatic {
                        Text(String(localized: "Try the local network first, then the private address, then enabled relays in order."))
                    } else {
                        Text(String(localized: "Only this route will be used. Your other saved routes will remain available."))
                    }
                }

                if draft.mode == .automatic || draft.mode == .privateNetwork {
                    privateAddress
                }
                if draft.mode == .automatic || draft.mode == .relay {
                    relay
                }
                if let route = alertRoute, route.keepsCredentials,
                   let endpoint = route.savedEndpoint {
                    alertSettings(endpoint)
                } else if store.contactAlerts.status(peer) != nil {
                    Section {
                        Text(String(localized: "Replacing the relay or choosing direct connections only turns off lost contact alerts when you save."))
                            .foregroundStyle(.secondary)
                    }
                }
            } else if errorMessage != nil {
                Button(String(localized: "Remove Connection Settings"), role: .destructive) {
                    save(nil)
                }
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(String(localized: "Connection Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Save")) {
                    if draft.mode == .automatic && draft.hasSavedRelays && !draft.useRelay {
                        removal = .all
                    } else {
                        save(draft)
                    }
                }
                .disabled(!loaded || store.contactAlerts.busy(peer))
            }
        }
        .sheet(isPresented: Binding(get: { scanningRelay != nil }, set: { if !$0 { scanningRelay = nil } })) {
            RelayCodeScannerView(diagnostics: store.diagnostics) { code in
                defer { scanningRelay = nil }
                guard draft.usesRelay,
                      let index = draft.relays.firstIndex(where: { $0.id == scanningRelay && $0.hosted }) else { return }
                draft.relays[index].hostedSetupCode = code
            }
        }
        .onChange(of: draft.relays) { errorMessage = nil }
        .confirmationDialog(removal?.title ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { choice in
            Button(String(localized: "Remove Route"), role: .destructive) {
                switch choice {
                case .all: save(draft)
                case .route(let id):
                    draft.removeRelay(id)
                    if expandedRelay == id { expandedRelay = nil }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(String(localized: "This will delete the saved relay credentials from this iPhone."))
        }
        .onAppear {
            guard !loaded else { return }
            do {
                draft = try store.routeDraft(for: peer)
                if draft.usesRelay { savedAlertRoute = draft.relays.first { $0.enabled && !$0.hosted }?.id }
                if draft.relays.count == 1 { expandedRelay = draft.relays.first?.id }
                loaded = true
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func alertSettings(_ endpoint: String) -> some View {
        let alerts = store.contactAlerts
        return Section {
            Text(verbatim: endpoint).font(.footnote).foregroundStyle(.secondary)
            if let problem = alerts.issues[peer.id] {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.red)
            }
            if let status = alerts.status(peer) {
                switch status {
                case .active:
                    Label(String(localized: "Heartbeat monitoring active"), systemImage: "checkmark.circle")
                case .waiting:
                    Text(String(localized: "Enable heartbeats for this iPhone on your Mac within 24 hours."))
                case .subscribed:
                    Text(String(localized: "Subscribed on this iPhone"))
                }
                Button(String(localized: "Check Subscription")) {
                    Task { await alerts.update(peer, action: .check) }
                }
                Button(String(localized: "Turn Off Alerts"), role: .destructive) {
                    Task { await alerts.update(peer, action: .disable) }
                }
            } else {
                Button(String(localized: "Enable Lost Contact Alerts")) {
                    Task { await alerts.update(peer, action: .enable(endpoint: endpoint)) }
                }
            }
            if alerts.busy(peer) { ProgressView() }
        } header: {
            Text(String(localized: "Lost Contact Alerts"))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "New subscriptions use the first enabled self-hosted relay."))
                Text(String(localized: "The saved relay receives this iPhone’s push token, a subscription ID and heartbeat times. Enable heartbeats separately on your Mac."))
                Text(String(localized: "After three minutes without a heartbeat, the relay can send this notification."))
                Text(String(localized: "CAFFEINATE_HEARTBEAT_MISSED", defaultValue: "Can’t reach your Mac right now.")).italic()
            }
        }
        .disabled(alerts.busy(peer))
    }

    private var privateAddress: some View {
        Section {
            if draft.mode == .automatic {
                Toggle(RemoteRoute.privateNetwork.label, isOn: $draft.useDirect)
            }
            if draft.mode == .privateNetwork || draft.useDirect {
                TextField(String(localized: "Host name or IP address"), text: $draft.host)
                    .keyboardType(.asciiCapable)
                TextField(String(localized: "TCP port"), text: $draft.port)
                    .keyboardType(.numberPad)
            }
        } footer: {
            if draft.mode == .privateNetwork || draft.useDirect {
                Text(String(localized: "Enter the address reachable over your private network and the fixed TCP port set on your Mac."))
            }
        }
    }

    private var relay: some View {
        Section {
            if draft.mode == .automatic {
                Toggle(RemoteRoute.relay.label, isOn: $draft.useRelay)
            }
            if draft.usesRelay {
                ForEach($draft.relays) { $route in
                    let firstSetup = draft.relays.count == 1 && route.savedEndpoint == nil && route.enabled
                    if !firstSetup, let index = draft.relays.firstIndex(where: { $0.id == route.id }) {
                        routeHeader($route, index: index)
                    }
                    if firstSetup || expandedRelay == route.id {
                        routeFields($route)
                    }
                }
                Button {
                    expandedRelay = draft.addRelay()
                } label: {
                    Label(String(localized: "Add Relay"), systemImage: "plus")
                }
                .accessibilityIdentifier("relay.add")
            }
        } header: {
            if draft.usesRelay { Text(String(localized: "Relay Routes")) }
        } footer: {
            if draft.usesRelay {
                Text(String(localized: "Enabled relays are tried in this order. New self-hosted relays go before the hosted relay until you customize the order."))
            }
        }
    }

    private func routeHeader(_ binding: Binding<PhoneRelayDraft>, index: Int) -> some View {
        let route = binding.wrappedValue
        let expanded = expandedRelay == route.id
        let title = route.hosted ? String(localized: "Hosted") : String(localized: "Self-hosted")
        return HStack(spacing: 12) {
            Button {
                expandedRelay = expanded ? nil : route.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.weight(.semibold)).frame(width: 12).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "\(index + 1). \(title)").font(.subheadline.weight(.medium))
                        if RelayConfiguration.endpointKey(for: route.address) != nil {
                            Text(verbatim: route.address).lineLimit(1).truncationMode(.middle)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("relay.route.\(index)")
            Toggle(String(localized: "Enabled"), isOn: binding.enabled)
                .labelsHidden().fixedSize()
                .accessibilityIdentifier("relay.enabled.\(index)")
            Menu {
                Button(String(localized: "Move Up"), systemImage: "arrow.up") { draft.moveRelay(route.id, by: -1) }
                    .disabled(index == 0)
                Button(String(localized: "Move Down"), systemImage: "arrow.down") { draft.moveRelay(route.id, by: 1) }
                    .disabled(index == draft.relays.count - 1)
                Button(String(localized: "Remove Route"), systemImage: "trash", role: .destructive) {
                    removal = .route(route.id)
                }
            } label: {
                Label(String(localized: "Edit"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .accessibilityIdentifier("relay.actions.\(index)")
        }
    }

    @ViewBuilder private func routeFields(_ route: Binding<PhoneRelayDraft>) -> some View {
        let row = route.wrappedValue
        Picker(String(localized: "Relay Service"), selection: route.hosted) {
            Text(String(localized: "Hosted")).tag(true)
            Text(String(localized: "Self-hosted")).tag(false)
        }
        .pickerStyle(.segmented)
        if row.hosted {
            LabeledContent(String(localized: "Relay URL"), value: RelayConfiguration.hostedEndpoint)
                .font(.subheadline)
            Button { scanningRelay = row.id } label: {
                Label(String(localized: "Scan Relay Code"), systemImage: "qrcode.viewfinder")
            }
            .accessibilityIdentifier("relay.scan")
            SecureField(String(localized: "Relay setup code"), text: route.hostedSetupCode)
                .keyboardType(.asciiCapable)
                .accessibilityIdentifier("relay.setupCode")
            Text(row.savedEndpoint == row.address
                 ? String(localized: "Leave the code empty to keep the saved hosted route. Lost contact alerts are unavailable on this relay.")
                 : String(localized: "Scan or paste the relay code from Network & Relay on your paired Mac. Tap Save to use caff.o.ke."))
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            TextField(String(localized: "Relay URL"), text: route.endpoint,
                      prompt: Text(verbatim: "wss://relay.example.com/v1/relay"))
                .keyboardType(.URL)
                .accessibilityIdentifier("relay.url")
            SecureField(String(localized: "Relay access token"), text: route.token)
                .keyboardType(.asciiCapable)
                .accessibilityIdentifier("relay.token")
            SecureField(String(localized: "Route secret"), text: route.secret)
                .keyboardType(.asciiCapable)
                .accessibilityIdentifier("relay.secret")
            Text(row.savedEndpoint == row.address
                 ? String(localized: "Leave both fields empty to keep the credentials in the Keychain.")
                 : String(localized: "Use the same access token and route secret as on your Mac. Disabling a single route keeps its credentials."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func save(_ value: RemoteRouteDraft?) {
        do {
            try store.saveRoutes(value, for: peer)
            draft = RemoteRouteDraft()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
