import CaffeinateCore
import Foundation

/// One Keychain item per pinned peer. The order and app-specific switches stay
/// with the credentials, never in JSONC or UserDefaults.
struct RelayProfiles {
    struct Entry: Codable {
        let version: Int
        let publicKey: Data
        var routes: [RelayRoute]
        var manuallyOrdered: Bool
        var heartbeat: Heartbeat?

        struct Heartbeat: Codable {
            let routeID: UUID
            let id: String
        }

        var subscription: String? { heartbeat?.id }

        init(peer: PairedPeer, routes: [RelayRoute] = []) {
            version = 2
            publicKey = peer.identityPublicKey
            self.routes = routes
            manuallyOrdered = false
        }

        mutating func add(_ configuration: RelayConfiguration) {
            let route = RelayRoute(configuration: configuration)
            if !manuallyOrdered, !configuration.isHosted,
               let hosted = routes.firstIndex(where: { $0.configuration.isHosted }) {
                routes.insert(route, at: hosted)
            } else {
                routes.append(route)
            }
        }

        func validate(_ peer: PairedPeer) throws {
            guard publicKey == peer.identityPublicKey else { throw CaffeinateCryptoError.identityKeyMismatch }
            guard version == 2, Set(routes.map(\.id)).count == routes.count,
                  Set(routes.map(\.configuration.endpointKey)).count == routes.count else {
                throw RelayError.invalidConfiguration
            }
            if let heartbeat {
                guard routes.contains(where: { $0.id == heartbeat.routeID && $0.enabled }) else {
                    throw RelayError.invalidConfiguration
                }
            }
        }
    }

    private struct Version: Decodable { let version: Int? }
    private struct Legacy: Decodable {
        let publicKey: Data
        let configuration: RelayConfiguration
        let subscription: String?
    }

    let storage: any SecureKeyStorage

    // Preserve the original account key so an edit atomically replaces the
    // single-route format and removal cannot resurrect a legacy credential.
    private func key(_ id: UUID) -> String { "relay.v1." + id.uuidString }

    func load(_ peer: PairedPeer) throws -> RelayConfiguration? {
        try entry(peer)?.routes.first?.configuration
    }

    func entry(_ peer: PairedPeer) throws -> Entry? {
        guard let bytes = try storage.loadData(for: key(peer.id)) else { return nil }
        let decoder = JSONDecoder()
        let entry: Entry
        if try decoder.decode(Version.self, from: bytes).version == nil {
            let legacy = try decoder.decode(Legacy.self, from: bytes)
            guard legacy.publicKey == peer.identityPublicKey else { throw CaffeinateCryptoError.identityKeyMismatch }
            // Keep the route ID stable on repeated reads until the first edit.
            let route = RelayRoute(id: peer.id, configuration: legacy.configuration)
            var migrated = Entry(peer: peer, routes: [route])
            if let id = legacy.subscription {
                migrated.heartbeat = .init(routeID: route.id, id: id)
            }
            entry = migrated
        } else {
            entry = try decoder.decode(Entry.self, from: bytes)
        }
        try entry.validate(peer)
        guard !entry.routes.isEmpty else { throw RelayError.invalidConfiguration }
        return entry
    }

    /// Called only after an authenticated direct request. Commit before sending
    /// the reply so a lost response is recoverable with exactly the same keys.
    func automaticRoute(for peer: PairedPeer) throws -> Entry? {
        if let saved = try entry(peer) {
            guard saved.routes.contains(where: { $0.configuration.isAutomaticHosted && $0.enabled }) else {
                return nil // never replace existing self-hosted, legacy or paused routes
            }
            return saved
        }
        let route = RelayRoute(configuration: .automaticHosted())
        let created = Entry(peer: peer, routes: [route])
        try created.validate(peer)
        try storage.insertData(JSONEncoder().encode(created), for: key(peer.id))
        return created
    }

    func save(_ entry: Entry, peer: PairedPeer) throws {
        try entry.validate(peer)
        if entry.routes.isEmpty { return try remove(peer.id) }
        try storage.saveData(JSONEncoder().encode(entry), for: key(peer.id))
    }

    func save(_ config: RelayConfiguration, peer: PairedPeer, subscription: String? = nil) throws {
        var entry = try entry(peer) ?? Entry(peer: peer)
        guard entry.routes.count <= 1 else { throw RelayError.invalidConfiguration }
        let route = RelayRoute(configuration: config)
        entry.routes = [route]
        entry.heartbeat = subscription.map { .init(routeID: route.id, id: $0) }
        try save(entry, peer: peer)
    }

    /// Re-read after async network work to preserve unrelated edits and reject
    /// late results for a removed, replaced or disabled route.
    func updateHeartbeat(_ subscription: String?, route: RelayRoute, peer: PairedPeer) throws {
        guard var entry = try entry(peer), entry.routes.contains(route), route.enabled,
              entry.heartbeat == nil || entry.heartbeat?.routeID == route.id else {
            throw RelayError.invalidConfiguration
        }
        entry.heartbeat = subscription.map { .init(routeID: route.id, id: $0) }
        try save(entry, peer: peer)
    }

    func remove(_ id: UUID) throws { try storage.deleteData(for: key(id)) }
}
