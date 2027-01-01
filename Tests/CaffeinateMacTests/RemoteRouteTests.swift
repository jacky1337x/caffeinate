import CaffeinateCore
import Foundation
import Network
import Testing

extension RemoteRouteStore {
    // Existing installations may still carry a manually configured v1 relay.
    func seedLegacyRelay(_ relay: RelayConfiguration, for peer: PairedPeer) throws {
        struct Legacy: Encodable {
            let identity: Data
            let mode = RemoteRoute.automatic
            let relay: RelayConfiguration
        }
        let item = Legacy(identity: peer.identityPublicKey, relay: relay)
        try storage.insertData(JSONEncoder().encode(item), for: "caffeinate.routes.v1." + peer.id.uuidString)
    }
}

struct RemoteRouteTests {
    private let mac = PairedPeer(id: UUID(), name: "Mac", identityPublicKey: Data(repeating: 1, count: 32),
                                 lastHost: "mac.local", lastPort: 4040)
    private let nearby = NWEndpoint.hostPort(host: "192.168.1.2", port: 4040)

    private var configured: RemoteRouteDraft {
        var draft = RemoteRouteDraft()
        draft.useDirect = true
        draft.host = "mac.private.example"
        draft.port = "4000"
        draft.useRelay = true
        draft.endpoint = "wss://relay.example.com/v1/relay"
        draft.token = String(repeating: "t", count: 40)
        draft.secret = RelayConfiguration.generateSecret()
        return draft
    }

    @Test func automaticTriesOnlyConfiguredRoutesInOrderAndDeduplicatesAddresses() throws {
        let last = NWEndpoint.hostPort(host: "mac.local", port: 4040)
        #expect(RemoteRoutes.standard.targets(discovered: last, peer: mac) == [.init(route: .local, endpoint: last)])
        let routes = try configured.resolve(previous: .standard)
        #expect(routes.targets(discovered: nearby, peer: mac) == [
            .init(route: .local, endpoint: nearby),
            .init(route: .local, endpoint: last),
            .init(route: .privateNetwork, endpoint: .hostPort(host: "mac.private.example", port: 4000)),
            .init(route: .relay, endpoint: nil, relay: routes.relay)
        ])
        var draft = configured
        draft.host = "mac.local"
        draft.port = "4040"
        let same = try draft.resolve(previous: .standard)
        #expect(same.targets(discovered: last, peer: mac).map(\.route) == [.local, .relay])
        var offline = mac
        offline.lastHost = nil
        #expect(RemoteRoutes.standard.targets(discovered: nil, peer: offline).isEmpty)
        #expect(routes.targets(discovered: nil, peer: offline).map(\.route) == [.privateNetwork, .relay])
    }

    @Test(arguments: [RemoteRoute.local, .privateNetwork, .relay])
    func explicitSelectionPreservesButNeverUsesOtherRoutes(mode: RemoteRoute) throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        let previous = try store.save(configured, for: mac)
        var draft = RemoteRouteDraft(previous)
        if mode != .privateNetwork {
            draft.host = "unfinished"
            draft.port = ""
        }
        if mode != .relay {
            draft.endpoint = "wss://other.example.com/v1/relay"
            draft.token = "unfinished"
        }
        draft.mode = mode
        _ = try store.save(draft, for: mac)
        let routes = try store.load(mac)
        let targets = routes.targets(discovered: nearby, peer: mac)
        #expect(!targets.isEmpty)
        #expect(targets.allSatisfy { $0.route == mode })
        #expect(routes.direct == previous.direct)
        #expect(routes.relay == previous.relay)
        var restored = RemoteRouteDraft(routes)
        restored.mode = .automatic
        #expect(try store.save(restored, for: mac) == previous)
    }

    @Test func onlyAutomaticModeAppliesDisabledRouteToggles() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        let initial = try store.save(configured, for: mac)
        var draft = RemoteRouteDraft(initial)
        draft.useDirect = false
        draft.useRelay = false
        draft.mode = .local
        let local = try store.save(draft, for: mac)
        #expect(local.direct == initial.direct && local.relay == initial.relay)
        draft.mode = .automatic
        _ = try store.save(draft, for: mac)
        #expect(try store.load(mac) == .standard)
    }

    @Test func selectingLocalDoesNotSaveNewHiddenFields() throws {
        var draft = configured
        draft.mode = .local
        let local = try draft.resolve(previous: .standard)
        #expect(local.direct == nil && local.relay == nil)
    }

    @Test func relayChangesCannotForwardStoredCredentials() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        let initial = try store.save(configured, for: mac)
        var draft = RemoteRouteDraft(try store.load(mac))
        #expect(draft.token.isEmpty && draft.secret.isEmpty)
        #expect(try store.save(draft, for: mac) == initial)
        draft.endpoint = "wss://other.example.com/v1/relay"
        #expect(throws: RemoteRouteError.self) { try store.save(draft, for: mac) }
        draft.secret = RelayConfiguration.generateSecret()
        #expect(throws: RemoteRouteError.self) { try store.save(draft, for: mac) }
        #expect(try store.load(mac) == initial)
        draft.token = String(repeating: "a", count: 32)
        let changed = try store.save(draft, for: mac)
        #expect(changed.relay?.endpoint.absoluteString == draft.endpoint)
        #expect(changed.relay?.token == draft.token)
        draft.useRelay = false
        _ = try store.save(draft, for: mac)
        #expect(try store.load(mac).relay == nil)
    }

    @Test func credentialsAreBoundToBothMacIdentifierAndPin() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        let saved = try store.save(configured, for: mac)
        let another = PairedPeer(id: UUID(), name: mac.name, identityPublicKey: mac.identityPublicKey)
        #expect(try store.load(another) == .standard)
        let changed = PairedPeer(id: mac.id, name: mac.name, identityPublicKey: Data(repeating: 2, count: 32))
        #expect(throws: RemoteRouteError.self) { try store.load(changed) }
        #expect(throws: RemoteRouteError.self) { try store.save(configured, for: changed) }
        #expect(try store.load(mac) == saved)
        try store.remove(mac)
        #expect(try store.load(mac) == .standard)
    }

    @Test func changingAddressesClearsCredentialsAndCannotCreateHostedRoutes() throws {
        var draft = configured
        draft.endpoint = "wss://CAFF.O.KE:443/v1/relay"
        #expect(draft.token.isEmpty && draft.secret.isEmpty)
        draft.token = UUID().uuidString
        draft.secret = RelayConfiguration.generateSecret()
        #expect(throws: RemoteRouteError.self) { try draft.resolve(previous: .standard) }
        draft.endpoint = "wss://another.example.com/v1/relay"
        #expect(draft.token.isEmpty && draft.secret.isEmpty)
    }

    @Test func automaticSetupOnlyInsertsOnceAndCannotOverwriteManualSettings() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        let stale = RemoteRouteDraft(try store.load(mac))
        #expect(try store.canRequestHostedRelay(for: mac))
        let relay = RelayConfiguration.automaticHosted()
        try store.installHostedRelay(relay, for: mac)
        let saved = try store.load(mac)
        #expect(saved.relay == relay && saved.alertRelay == relay && saved.mode == .automatic)
        #expect(try !store.canRequestHostedRelay(for: mac))
        #expect(throws: RemoteRouteError.self) { try store.save(stale, for: mac) }
        #expect(throws: KeychainError.self) { try store.installHostedRelay(.automaticHosted(), for: mac) }
        #expect(try store.load(mac) == saved)
        let changed = PairedPeer(id: mac.id, name: mac.name, identityPublicKey: DeviceIdentity().publicKeyData)
        #expect(throws: RemoteRouteError.self) { try store.load(changed) }

        try store.remove(mac)
        let custom = try store.save(configured, for: mac)
        #expect(try !store.canRequestHostedRelay(for: mac))
        #expect(throws: KeychainError.self) { try store.installHostedRelay(relay, for: mac) }
        #expect(try store.load(mac) == custom)
    }

    @Test(arguments: [false, true])
    func disabledAndRemovedHostedRoutesStayOffAcrossLaunches(legacy: Bool) throws {
        let storage = InMemorySecureStorage()
        let store = RemoteRouteStore(storage: storage)
        if legacy {
            let old = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint,
                                             token: UUID().uuidString, secret: RelayConfiguration.generateSecret())
            try store.seedLegacyRelay(old, for: mac)
        } else {
            try store.installHostedRelay(.automaticHosted(), for: mac)
        }
        let saved = try store.load(mac)
        var draft = RemoteRouteDraft(saved)
        #expect(draft.hasHosted && draft.token.isEmpty && draft.secret.isEmpty)
        draft.relays[0].enabled = false
        let disabled = try store.save(draft, for: mac)
        #expect(disabled.relays.first?.configuration == saved.relay)
        #expect(disabled.relay == nil && disabled.alertRelay == nil)
        let reopened = RemoteRouteStore(storage: storage)
        #expect(try !reopened.canRequestHostedRelay(for: mac))
        draft = RemoteRouteDraft(try reopened.load(mac))
        draft.relays[0].enabled = true
        #expect(try reopened.save(draft, for: mac) == saved)
        draft.removeRelay(draft.relays[0].id)
        #expect(try reopened.save(draft, for: mac) == .standard)
        #expect(try !store.canRequestHostedRelay(for: mac))
        #expect(throws: KeychainError.self) { try store.installHostedRelay(.automaticHosted(), for: mac) }
        try store.remove(mac)
        #expect(try store.canRequestHostedRelay(for: mac))
    }

    @Test func invalidStorageCannotEnableOtherRoutes() throws {
        struct Corrupt: SecureKeyStorage {
            func loadData(for key: String) throws -> Data? { Data("{}".utf8) }
            func saveData(_ data: Data, for key: String) throws {}
            func deleteData(for key: String) throws {}
        }
        let store = RemoteRouteStore(storage: Corrupt())
        #expect(throws: RemoteRouteError.self) { try store.load(mac) }
    }

    @Test func oldKeychainRecordMigratesInPlaceWithoutReenteringSecrets() throws {
        struct OldRecord: Encodable {
            let identity: Data
            let mode: RemoteRoute
            let direct: PrivateAddress?
            let relay: RelayConfiguration?
        }
        let initial = try configured.resolve(previous: .standard)
        let item = OldRecord(identity: mac.identityPublicKey, mode: initial.mode, direct: initial.direct, relay: initial.relay)
        let storage = InMemorySecureStorage()
        let key = "caffeinate.routes.v1." + mac.id.uuidString
        try storage.saveData(JSONEncoder().encode(item), for: key)
        let store = RemoteRouteStore(storage: storage)
        let loaded = try store.load(mac)
        #expect(loaded.direct == initial.direct)
        #expect(loaded.relays.count == 1 && loaded.relay == initial.relay)
        let draft = RemoteRouteDraft(loaded)
        #expect(draft.relays.allSatisfy { $0.token.isEmpty && $0.secret.isEmpty })
        #expect(try store.save(draft, for: mac) == loaded)
        let data = try #require(try storage.loadData(for: key))
        let record = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(record["relay"] == nil && record["relays"] != nil)
        #expect(try store.load(mac) == loaded)
    }

    @Test func relayOrderAndEnabledStateAreIndependentForEachMac() throws {
        let storage = InMemorySecureStorage()
        let store = RemoteRouteStore(storage: storage)
        let secondMac = PairedPeer(id: UUID(), name: mac.name, identityPublicKey: Data(repeating: 3, count: 32))
        var other = configured
        other.secret = RelayConfiguration.generateSecret()
        let unaffected = try store.save(other, for: secondMac)

        var draft = configured
        let second = draft.addRelay()
        draft.relays[1].endpoint = "wss://second.example.com/v1/relay"
        draft.relays[1].token = UUID().uuidString
        draft.relays[1].secret = RelayConfiguration.generateSecret()
        let saved = try store.save(draft, for: mac)
        #expect(saved.relays.count == 2)
        draft = RemoteRouteDraft(saved)
        draft.moveRelay(second, by: -1)
        let reordered = try store.save(draft, for: mac)
        #expect(reordered.relays == Array(saved.relays.reversed()))
        #expect(reordered.targets(discovered: nearby, peer: mac).map(\.route) == [
            .local, .local, .privateNetwork, .relay, .relay
        ])
        #expect(reordered.targets(discovered: nil, peer: mac).compactMap(\.relay) == reordered.relays.map(\.configuration))
        #expect(reordered.relayForAlerts(endpoint: saved.relay?.endpoint.absoluteString) == saved.relay)

        draft.relays[0].enabled = false
        let disabled = try store.save(draft, for: mac)
        #expect(disabled.relay == saved.relay)
        #expect(disabled.targets(discovered: nearby, peer: mac).compactMap(\.relay) == [saved.relays[0].configuration])
        #expect(disabled.relayForAlerts(endpoint: saved.relays[1].configuration.endpoint.absoluteString) == nil)
        draft = RemoteRouteDraft(try store.load(mac))
        draft.relays[1].enabled = false
        draft.mode = .relay
        #expect(throws: RelayListError.self) { try store.save(draft, for: mac) }
        #expect(try store.load(mac) == disabled)
        draft.mode = .automatic
        let paused = try store.save(draft, for: mac)
        #expect(paused.relay == nil && paused.relays.count == 2)
        draft = RemoteRouteDraft(paused)
        draft.relays[1].enabled = true
        draft.removeRelay(second)
        let remaining = try store.save(draft, for: mac)
        #expect(remaining.relays == [saved.relays[0]])
        try store.remove(mac)
        #expect(try store.load(mac) == .standard)
        #expect(try store.load(secondMac) == unaffected)
    }

    @Test func duplicateEndpointsAndCrossRowCredentialReuseAreRejectedAtomically() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        var draft = configured
        draft.addRelay()
        draft.relays[1].endpoint = "wss://RELAY.example.com:443/v1/relay"
        draft.relays[1].token = UUID().uuidString
        draft.relays[1].secret = RelayConfiguration.generateSecret()
        #expect(throws: RelayListError.self) { try store.save(draft, for: mac) }
        #expect(try store.load(mac) == .standard)
        draft.relays[1].endpoint = "wss://second.example.com/v1/relay"
        draft.relays[1].token = UUID().uuidString
        draft.relays[1].secret = RelayConfiguration.generateSecret()
        let saved = try store.save(draft, for: mac)
        draft = RemoteRouteDraft(saved)
        let first = draft.relays[0].endpoint
        draft.relays[0].endpoint = draft.relays[1].endpoint
        draft.relays[1].endpoint = first
        #expect(throws: RemoteRouteError.self) { try store.save(draft, for: mac) }
        #expect(try store.load(mac) == saved)
    }

    @Test func selfHostedPrecedesHostedUnlessTheUserHasChosenAnOrder() throws {
        let hosted = RelayConfiguration.automaticHosted()
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        try store.installHostedRelay(hosted, for: mac)
        let first = try store.load(mac)
        var draft = RemoteRouteDraft(first)
        draft.mode = .relay
        draft.addRelay()
        #expect(!draft.relays[0].hosted && draft.relays[1].hosted)
        draft.endpoint = configured.endpoint
        draft.token = UUID().uuidString
        draft.secret = RelayConfiguration.generateSecret()
        let automatic = try store.save(draft, for: mac)
        #expect(automatic.targets(discovered: nearby, peer: mac).compactMap(\.relay).last == hosted)
        #expect(automatic.alertRelay?.endpoint.absoluteString == configured.endpoint)
        #expect(automatic.relayForAlerts(endpoint: RelayConfiguration.hostedEndpoint) == hosted)
        draft = RemoteRouteDraft(automatic)
        draft.moveRelay(first.relays[0].id, by: -1)
        let chosen = try store.save(draft, for: mac)
        #expect(chosen.targets(discovered: nil, peer: mac).compactMap(\.relay).first == hosted)
        #expect(chosen.relay == hosted && chosen.alertRelay == hosted)
        #expect(chosen.relayForAlerts(endpoint: configured.endpoint) == automatic.alertRelay)
        draft = RemoteRouteDraft(chosen)
        draft.relays[0].enabled = false
        let paused = try draft.resolve(previous: chosen)
        #expect(paused.alertRelay == automatic.alertRelay)
        #expect(paused.relayForAlerts(endpoint: RelayConfiguration.hostedEndpoint) == nil)
        draft = RemoteRouteDraft(try store.load(mac))
        let third = draft.addRelay()
        #expect(draft.relays[0].hosted && draft.relays.last?.id == third)
    }

    @Test func addingAndRemovingTheOnlyCustomRelay() throws {
        let store = RemoteRouteStore(storage: InMemorySecureStorage())
        var draft = RemoteRouteDraft()
        draft.mode = .relay
        let id = draft.addRelay()
        draft.endpoint = configured.endpoint
        draft.token = configured.token
        draft.secret = RelayConfiguration.generateSecret()
        let saved = try store.save(draft, for: mac)
        #expect(saved.relays.map(\.id) == [id])
        draft = RemoteRouteDraft(saved)
        draft.removeRelay(id)
        #expect(draft.mode == .automatic && !draft.useRelay)
        #expect(try draft.resolve(previous: saved) == .standard)
        draft.mode = .local
        _ = try store.save(draft, for: mac)
        #expect(try store.load(mac).relays.isEmpty)
    }

    @Test func privateNetworkAcceptsDNSAndIPAddressesOnly() throws {
        for host in ["mac", "mac.private.example.", "100.64.10.5", "fd00::1234", "[fd00::1]"] {
            let address = try PrivateAddress(host: host, port: "65535")
            #expect(!address.host.isEmpty)
        }
        for host in ["", "wss://example.com", "user@host", "ip:1234", "a..b", "999.400.1.1", "foo/bar", "[mac]"] {
            #expect(throws: RemoteRouteError.self) { try PrivateAddress(host: host, port: "80") }
        }
        for port in ["", "0", "65536", "-1", "abc"] {
            #expect(throws: RemoteRouteError.self) { try PrivateAddress(host: "mac", port: port) }
        }
    }

    @Test func onlyNetworkUnavailabilityAllowsFallback() {
        #expect(CaffeinateClient.canTryNextRoute(after: CaffeinateClientError.connectionClosed))
        #expect(CaffeinateClient.canTryNextRoute(after: RelayError.offline))
        #expect(!CaffeinateClient.canTryNextRoute(after: RelayError.rejected))
        #expect(!CaffeinateClient.canTryNextRoute(after: RelayError.protocolViolation))
        #expect(!CaffeinateClient.canTryNextRoute(after: RelayError.invalidFrame))
        #expect(!CaffeinateClient.canTryNextRoute(after: CaffeinateCryptoError.identityKeyMismatch))
        #expect(!CaffeinateClient.canTryNextRoute(after: CaffeinateCryptoError.invalidSignature))
    }
}
