import CaffeinateCore
import Foundation
import Network

enum RemoteRoute: String, Codable, CaseIterable, Identifiable {
    case automatic, local, privateNetwork, relay

    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .local: String(localized: "Local Network")
        case .privateNetwork: String(localized: "Private Network")
        case .relay: String(localized: "Relay")
        }
    }

    var icon: String {
        switch self {
        case .automatic: "arrow.triangle.branch"
        case .local: "wifi"
        case .privateNetwork: "network"
        case .relay: "point.3.connected.trianglepath.dotted"
        }
    }
}

enum RemoteRouteError: LocalizedError {
    case endpoint, privateAddress, credentials, hostedSetup, identity, storage, unavailable

    var errorDescription: String? {
        switch self {
        case .endpoint:
            String(localized: "Use the full wss:// relay address and enter the relay access token and route secret.")
        case .privateAddress:
            String(localized: "Enter a host name or IP address and a port from 1 to 65535.")
        case .credentials:
            String(localized: "Enter both credentials again when changing the relay address.")
        case .hostedSetup:
            String(localized: "This relay code is invalid, expired, or for a different device. Get a new code from your paired Mac.")
        case .identity:
            String(localized: "The Mac identity has changed. Check the pairing before connecting.")
        case .storage:
            String(localized: "Could not access connection settings. Check the Keychain and try again.")
        case .unavailable:
            String(localized: "No address is available for the selected route. Check the connection settings for this Mac.")
        }
    }
}

struct PrivateAddress: Codable, Equatable {
    let host: String
    let port: UInt16

    init(host: String, port: String) throws {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
            guard IPv6Address(value) != nil else { throw RemoteRouteError.privateAddress }
        }
        guard !value.isEmpty, value.utf8.count <= 253,
              !port.isEmpty, port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(port), number > 0 else { throw RemoteRouteError.privateAddress }
        if IPv4Address(value) == nil && IPv6Address(value) == nil {
            let name = value.hasSuffix(".") ? value.dropLast() : value[...]
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard !name.allSatisfy({ $0.isNumber || $0 == "." }),
                  labels.allSatisfy({ label in
                      (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                        && label.utf8.allSatisfy { byte in
                            (65...90).contains(byte) || (97...122).contains(byte)
                                || (48...57).contains(byte) || byte == 45
                        }
                  }) else { throw RemoteRouteError.privateAddress }
        }
        self.host = value
        self.port = number
    }
}

struct RemoteRoutes: Equatable {
    struct Target: Equatable {
        let route: RemoteRoute
        let endpoint: NWEndpoint?
        var relay: RelayConfiguration?
    }

    let mode: RemoteRoute
    let direct: PrivateAddress?
    let relays: [RelayRoute]
    var customizedRelayOrder = false

    static let standard = RemoteRoutes(mode: .automatic, direct: nil, relays: [])

    var relay: RelayConfiguration? {
        relays.first { $0.enabled }?.configuration
    }

    var alertRelay: RelayConfiguration? {
        relayForAlerts(endpoint: nil)
    }

    // Only a new subscription follows priority. Never fall back to another
    // operator when an existing subscription's route is no longer enabled.
    func relayForAlerts(endpoint: String?) -> RelayConfiguration? {
        guard mode == .automatic || mode == .relay else { return nil }
        guard let endpoint else { return relay }
        return relays.first {
            $0.enabled && $0.configuration.endpoint.absoluteString == endpoint
        }?.configuration
    }

    func targets(discovered: NWEndpoint?, peer: PairedPeer) -> [Target] {
        var targets = [Target]()
        if mode == .automatic || mode == .local {
            if let discovered { targets.append(.init(route: .local, endpoint: discovered)) }
            if let host = peer.lastHost, !host.isEmpty, let number = peer.lastPort, number > 0,
               let port = NWEndpoint.Port(rawValue: number) {
                let last = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
                if last != discovered { targets.append(.init(route: .local, endpoint: last)) }
            }
        }
        if mode == .automatic || mode == .privateNetwork, let direct, let port = NWEndpoint.Port(rawValue: direct.port) {
            let target = NWEndpoint.hostPort(host: NWEndpoint.Host(direct.host), port: port)
            if !targets.contains(where: { $0.endpoint == target }) {
                targets.append(.init(route: .privateNetwork, endpoint: target))
            }
        }
        if mode == .automatic || mode == .relay {
            for relay in relays where relay.enabled {
                targets.append(.init(route: .relay, endpoint: nil, relay: relay.configuration))
            }
        }
        return targets
    }
}

enum RelayListError: LocalizedError {
    case duplicate, noneEnabled

    var errorDescription: String? {
        switch self {
        case .duplicate: String(localized: "Enter a different relay URL for each route.")
        case .noneEnabled: String(localized: "Enable at least one relay or choose another connection route.")
        }
    }
}

/// A draft retains the saved row ID and URL, never the stored credentials.
struct PhoneRelayDraft: Identifiable, Equatable {
    let id: UUID
    var enabled: Bool
    let savedEndpoint: String?
    var endpoint: String {
        didSet {
            guard oldValue != endpoint else { return }
            hostedSetupCode = ""
            token = ""
            secret = ""
        }
    }
    var token = ""
    var secret = ""
    var hostedSetupCode = ""

    init(_ route: RelayRoute? = nil, hosted: Bool = true) {
        id = route?.id ?? UUID()
        enabled = route?.enabled ?? true
        savedEndpoint = route?.configuration.endpoint.absoluteString
        endpoint = savedEndpoint ?? (hosted ? RelayConfiguration.hostedEndpoint : "")
    }

    var hosted: Bool {
        get { RelayConfiguration.endpointKey(for: address) == RelayConfiguration.hostedEndpoint }
        set {
            guard newValue != hosted else { return }
            if newValue {
                endpoint = RelayConfiguration.hostedEndpoint
            } else if let savedEndpoint, RelayConfiguration.endpointKey(for: savedEndpoint) != RelayConfiguration.hostedEndpoint {
                endpoint = savedEndpoint
            } else {
                endpoint = ""
            }
        }
    }

    var address: String { endpoint.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isPlaceholder: Bool {
        savedEndpoint == nil && (address.isEmpty || hosted) &&
        hostedSetupCode.isEmpty && token.isEmpty && secret.isEmpty
    }

    var keepsCredentials: Bool {
        savedEndpoint == address && hostedSetupCode.isEmpty && token.isEmpty && secret.isEmpty
    }

    func resolve(previous: RelayRoute?, mac: PairedPeer?, phone: DeviceIdentity?) throws -> RelayRoute {
        let configuration: RelayConfiguration
        if let previous, previous.id == id, previous.configuration.endpoint.absoluteString == address, keepsCredentials {
            configuration = previous.configuration
        } else if hosted {
            // Validate only at Save. A code may expire while editing another row.
            guard let mac, let phone,
                  let imported = try? RelayConfiguration.fromHostedSetupCode(
                    hostedSetupCode.trimmingCharacters(in: .whitespacesAndNewlines), mac: mac, phone: phone
                  ) else { throw RemoteRouteError.hostedSetup }
            configuration = imported
        } else {
            guard !token.isEmpty && !secret.isEmpty else {
                throw savedEndpoint == nil ? RemoteRouteError.endpoint : RemoteRouteError.credentials
            }
            do {
                configuration = try RelayConfiguration(endpoint: address, token: token, secret: secret)
            } catch { throw RemoteRouteError.endpoint }
        }
        return RelayRoute(id: id, configuration: configuration, enabled: enabled)
    }
}

struct RemoteRouteDraft {
    var mode: RemoteRoute
    var useDirect = false
    var host = ""
    var port = ""
    var useRelay: Bool
    var relays: [PhoneRelayDraft]
    private(set) var customizedRelayOrder: Bool
    private var removed = Set<UUID>()

    var usesRelay: Bool { mode == .relay || (mode == .automatic && useRelay) }
    var hasSavedRelays: Bool { relays.contains { $0.savedEndpoint != nil } }

    // Single-route entry points for existing callers. Removing the last row
    // resets it to a blank opt-in editor rather than leaving an invalid index.
    var endpoint: String { get { relays[0].endpoint } set { relays[0].endpoint = newValue } }
    var token: String { get { relays[0].token } set { relays[0].token = newValue } }
    var secret: String { get { relays[0].secret } set { relays[0].secret = newValue } }
    var hosted: Bool { get { relays[0].hosted } set { relays[0].hosted = newValue } }
    var hostedSetupCode: String { get { relays[0].hostedSetupCode } set { relays[0].hostedSetupCode = newValue } }

    init(_ routes: RemoteRoutes = .standard) {
        mode = routes.mode
        if let direct = routes.direct {
            useDirect = true
            host = direct.host
            port = String(direct.port)
        }
        useRelay = !routes.relays.isEmpty
        relays = routes.relays.isEmpty ? [PhoneRelayDraft()] : routes.relays.map { PhoneRelayDraft($0) }
        customizedRelayOrder = routes.customizedRelayOrder
    }

    @discardableResult
    mutating func addRelay() -> UUID {
        let row = PhoneRelayDraft(hosted: false)
        if !customizedRelayOrder, let hosted = relays.firstIndex(where: { $0.hosted }) {
            relays.insert(row, at: hosted)
        } else {
            relays.append(row)
        }
        useRelay = true
        return row.id
    }

    mutating func moveRelay(_ id: UUID, by offset: Int) {
        guard let index = relays.firstIndex(where: { $0.id == id }), relays.indices.contains(index + offset) else { return }
        let row = relays.remove(at: index)
        relays.insert(row, at: index + offset)
        customizedRelayOrder = true
    }

    mutating func removeRelay(_ id: UUID) {
        removed.insert(id)
        relays.removeAll { $0.id == id }
        if relays.isEmpty {
            relays = [PhoneRelayDraft()]
            useRelay = false
            if mode == .relay { mode = .automatic }
            customizedRelayOrder = false
        }
    }

    func resolve(previous: RemoteRoutes, mac: PairedPeer? = nil, phone: DeviceIdentity? = nil) throws -> RemoteRoutes {
        // Keep stored values for hidden routes. Draft edits to those routes
        // may be incomplete and must not be validated or saved.
        let direct: PrivateAddress?
        if mode == .privateNetwork || (mode == .automatic && useDirect) {
            direct = try PrivateAddress(host: host, port: port)
        } else {
            direct = mode == .automatic ? nil : previous.direct
        }
        guard usesRelay else {
            let retained = mode == .automatic ? [] : previous.relays.filter { !removed.contains($0.id) }
            return RemoteRoutes(mode: mode, direct: direct, relays: retained,
                                customizedRelayOrder: !retained.isEmpty && previous.customizedRelayOrder)
        }
        // Adding a custom route before filling the preset must not implicitly
        // enroll the hosted service or require a code for that unused preset.
        let filled = relays.filter { !$0.isPlaceholder }
        let rows = filled.isEmpty ? relays : filled
        if mode == .relay && !rows.contains(where: { $0.enabled }) { throw RelayListError.noneEnabled }
        let saved = Dictionary(uniqueKeysWithValues: previous.relays.map { ($0.id, $0) })
        var ids = Set<UUID>()
        var endpoints = Set<String>()
        let resolved = try rows.map { row in
            guard ids.insert(row.id).inserted else { throw RelayListError.duplicate }
            let route = try row.resolve(previous: saved[row.id], mac: mac, phone: phone)
            guard endpoints.insert(route.configuration.endpointKey).inserted else { throw RelayListError.duplicate }
            return route
        }
        let ordered = customizedRelayOrder ? resolved :
            resolved.filter { !$0.configuration.isHosted } + resolved.filter { $0.configuration.isHosted }
        return RemoteRoutes(mode: mode, direct: direct, relays: ordered, customizedRelayOrder: customizedRelayOrder)
    }
}

/// One item per Mac. Binding credentials to the pin prevents a changed pairing
/// from inheriting a former Mac's relay. Unreadable settings must not silently
/// permit automatic routing.
struct RemoteRouteStore {
    private struct Item: Codable {
        let identity: Data
        let mode: RemoteRoute
        let direct: PrivateAddress?
        let relay: RelayConfiguration? // v1 single route, read only
        let relays: [RelayRoute]?
        let customizedRelayOrder: Bool?
    }

    let storage: any SecureKeyStorage
    private func key(_ peer: PairedPeer) -> String { "caffeinate.routes.v1." + peer.id.uuidString }

    func load(_ peer: PairedPeer) throws -> RemoteRoutes {
        do {
            guard let data = try storage.loadData(for: key(peer)) else { return .standard }
            let item = try JSONDecoder().decode(Item.self, from: data)
            guard item.identity == peer.identityPublicKey else { throw RemoteRouteError.identity }
            let direct = try item.direct.map { try PrivateAddress(host: $0.host, port: String($0.port)) }
            // A deterministic local ID keeps the old row stable across reads
            // until the first explicit save migrates the original Keychain item.
            let relays = item.relays ?? item.relay.map { [RelayRoute(id: peer.id, configuration: $0)] } ?? []
            guard item.relay == nil || item.relays == nil,
                  Set(relays.map(\.id)).count == relays.count,
                  Set(relays.map { $0.configuration.endpointKey }).count == relays.count,
                  item.mode != .relay || relays.contains(where: { $0.enabled }),
                  item.mode != .privateNetwork || direct != nil else { throw RemoteRouteError.storage }
            return RemoteRoutes(mode: item.mode, direct: direct, relays: relays,
                                customizedRelayOrder: item.customizedRelayOrder ?? false)
        } catch let error as RemoteRouteError {
            throw error
        } catch {
            throw RemoteRouteError.storage
        }
    }

    func save(_ draft: RemoteRouteDraft, for peer: PairedPeer, phone: DeviceIdentity? = nil) throws -> RemoteRoutes {
        let routes = try draft.resolve(previous: load(peer), mac: peer, phone: phone)
        if routes == .standard {
            try remove(peer)
        } else {
            do {
                let item = Item(identity: peer.identityPublicKey, mode: routes.mode, direct: routes.direct, relay: nil,
                                relays: routes.relays, customizedRelayOrder: routes.customizedRelayOrder)
                try storage.saveData(JSONEncoder().encode(item), for: key(peer))
            } catch { throw RemoteRouteError.storage }
        }
        return routes
    }

    func remove(_ peer: PairedPeer) throws {
        do { try storage.deleteData(for: key(peer)) }
        catch { throw RemoteRouteError.storage }
    }
}
