import CaffeinateCore
import Foundation
import Testing

@MainActor
struct RelayProfileTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }
    private let phone = PairedPeer(id: UUID(), name: "Phone", identityPublicKey: Data(repeating: 1, count: 32))
    private var otherIdentity: PairedPeer {
        PairedPeer(id: phone.id, name: phone.name, identityPublicKey: Data(repeating: 2, count: 32))
    }

    private func configuration(_ endpoint: String = "wss://relay.example.com/v1/relay") throws -> RelayConfiguration {
        try RelayConfiguration(endpoint: endpoint,
                               token: UUID().uuidString, secret: RelayConfiguration.generateSecret())
    }

    private func stop(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func multiplePhonesRegisterTheirOwnOrderedRoutesAtTheSameAddresses() throws {
        let storage = InMemorySecureStorage()
        let profiles = RelayProfiles(storage: storage)
        let trust = TrustStore(storage: storage)
        _ = trust.localIdentity()
        let second = PairedPeer(id: UUID(), name: phone.name, identityPublicKey: otherIdentity.identityPublicKey)
        trust.upsertPeer(phone)
        trust.upsertPeer(second)
        let rig = PowerRig(configFile: file, storage: storage)
        defer { stop(rig) }
        let app = rig.app
        let hosted = try configuration(RelayConfiguration.hostedEndpoint)
        let own = try configuration()
        let backup = try configuration("wss://backup.example.com/v1/relay")
        let other = try configuration()
        try app.addRelay(hosted, for: phone)
        try app.addRelay(own, for: phone)
        try app.addRelay(other, for: second)
        let list = try #require(app.relayRoutes[phone.id])
        #expect(list.map(\.endpoint) == [own.endpoint, hosted.endpoint])
        #expect(try profiles.load(second) == other)
        let duplicate = try configuration("wss://RELAY.example.com:443/v1/relay")
        #expect(throws: RelayError.self) { try app.addRelay(duplicate, for: phone) }
        #expect(throws: RelayError.self) { try app.replaceRelay(list[1].id, with: duplicate, for: phone) }
        #expect(throws: RelayError.self) { try app.removeRelay(list[0].id, for: second) }
        #expect(throws: CaffeinateCryptoError.self) { try app.addRelay(backup, for: otherIdentity) }
        #expect(app.relayRoutes[phone.id] == list)
        try app.moveRelay(list[1].id, up: true, for: phone)
        try app.setRelayRouteEnabled(false, routeID: list[0].id, for: phone)
        try app.addRelay(backup, for: phone)
        app.reloadRelays(for: phone)
        let updated = try #require(try profiles.entry(phone))
        #expect(updated.routes.map(\.configuration) == [hosted, own, backup])
        #expect(updated.routes.map(\.enabled) == [true, false, true])
        #expect(updated.heartbeat == nil)
        try app.replaceRelay(list[0].id, with: duplicate, for: phone)
        let replacement = try #require(app.relayRoutes[phone.id]?[1])
        #expect(!replacement.enabled && replacement.id != list[0].id)
        try app.removeRelay(list[1].id, for: phone)
        #expect(app.relayRoutes[phone.id]?.count == 2)
        app.revokePairedPeer(phone)
        #expect(app.relayRoutes[phone.id] == nil)
        #expect(try profiles.entry(phone) == nil)
        #expect(try profiles.load(second) == other)
        #expect(app.relayRoutes[second.id]?.count == 1)
        #expect(!app.relayEnabled && app.heartbeats.states.isEmpty)
    }

    @Test func oldRecordMigratesInPlaceAndHeartbeatStaysOnItsOriginalRoute() throws {
        struct Legacy: Encodable {
            let publicKey: Data
            let configuration: RelayConfiguration
            let subscription: String
        }
        let storage = InMemorySecureStorage()
        let profiles = RelayProfiles(storage: storage)
        let trust = TrustStore(storage: storage)
        _ = trust.localIdentity()
        trust.upsertPeer(phone)
        let custom = try configuration()
        let watch = String(repeating: "b", count: 32)
        let old = Legacy(publicKey: phone.identityPublicKey, configuration: custom, subscription: watch)
        let key = "relay.v1." + phone.id.uuidString
        try storage.saveData(JSONEncoder().encode(old), for: key)
        let rig = PowerRig(configFile: file, storage: storage)
        defer { stop(rig) }
        let app = rig.app
        let id = try #require(app.relayRoutes[phone.id]?.first?.id)
        try app.addRelay(configuration(RelayConfiguration.hostedEndpoint), for: phone)
        try app.moveRelay(id, up: false, for: phone)
        let record = try #require(try profiles.entry(phone))
        #expect(record.heartbeat?.routeID == id && record.subscription == watch)
        #expect(record.routes.last?.configuration == custom)
        let hosted = record.routes[0]
        #expect(throws: RelayError.self) { try profiles.updateHeartbeat(watch, route: hosted, peer: phone) }
        try app.setRelayRouteEnabled(false, routeID: id, for: phone)
        try app.setRelayRouteEnabled(true, routeID: id, for: phone)
        #expect(try profiles.entry(phone)?.heartbeat == nil)
        try profiles.updateHeartbeat(watch, route: hosted, peer: phone)
        try app.moveRelay(id, up: true, for: phone)
        #expect(try profiles.entry(phone)?.heartbeat?.routeID == hosted.id)
        try app.removeRelay(id, for: phone)
        #expect(try profiles.entry(phone)?.subscription == watch)
        try app.setRelayRouteEnabled(false, routeID: hosted.id, for: phone)
        #expect(try profiles.entry(phone)?.heartbeat == nil)
        #expect(throws: RelayError.self) { try profiles.updateHeartbeat(watch, route: hosted, peer: phone) }
        try app.removeRelay(hosted.id, for: phone)
        #expect(try storage.loadData(for: key) == nil)
    }

    @Test func automaticRoutesAreIdempotentPrivateAndRespectExistingChoices() throws {
        let storage = InMemorySecureStorage()
        let profiles = RelayProfiles(storage: storage)
        let second = PairedPeer(id: UUID(), name: "Another", identityPublicKey: otherIdentity.identityPublicKey)
        let original = try #require(try profiles.automaticRoute(for: phone)?.routes.first)
        #expect(original.enabled && original.configuration.isAutomaticHosted)
        #expect(try profiles.automaticRoute(for: phone)?.routes == [original])
        #expect(try profiles.automaticRoute(for: second)?.routes.first?.configuration != original.configuration)
        #expect(throws: CaffeinateCryptoError.self) { try profiles.automaticRoute(for: otherIdentity) }
        var saved = try #require(try profiles.entry(phone))
        saved.routes[0].enabled = false
        try profiles.save(saved, peer: phone)
        #expect(try profiles.automaticRoute(for: phone) == nil)
        #expect(try profiles.entry(phone)?.routes == saved.routes)
        try profiles.remove(phone.id)
        #expect(try profiles.automaticRoute(for: phone)?.routes.first?.configuration != original.configuration)
        for endpoint in [RelayConfiguration.hostedEndpoint, "wss://relay.example.com/v1/relay"] {
            let existing = try configuration(endpoint)
            try profiles.save(existing, peer: phone)
            #expect(try profiles.automaticRoute(for: phone) == nil)
            #expect(try profiles.load(phone) == existing)
        }
    }

    @Test(arguments: [false, true])
    func migrateDefaultRelayOnlyWithoutSavedRoutes(existing: Bool) throws {
        let initial = try PowerPreferences.initial()
        #expect(PowerPreferences(initial).relay)
        let previous = String(decoding: initial.data, as: UTF8.self)
            .replacingOccurrences(of: "    // Paired devices can use the built-in relay when direct connections fail.\n", with: "")
            .replacingOccurrences(of: #""relay": { "enabled": true }"#, with: #""relay": { "enabled": false }"#)
        _ = try file.createIfNeeded(ConfigDocument(data: Data(previous.utf8)))
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = PowerRig(bootstrap: false)
        if existing {
            let trust = TrustStore(storage: rig.storage)
            _ = try trust.prepareIdentity()
            trust.upsertPeer(phone)
            try RelayProfiles(storage: rig.storage).save(configuration(), peer: phone)
        }
        func launch() -> AppState {
            let app = AppState(defaults: rig.defaults, configFile: file, storage: rig.storage,
                               loopbackOnly: true, monitor: rig.monitor, assertions: rig.assertions,
                               keeper: rig.keeper, workDisplays: rig.workDisplays, performance: rig.performance,
                               sleep: rig.sleep, requestLock: { false })
            app.bootstrap()
            return app
        }
        let first = launch()
        #expect(first.relayEnabled == !existing)
        #expect(first.relayRoutes.isEmpty == !existing)
        if !existing { first.setRelayEnabled(false) }
        first.shutdown()
        let second = launch()
        defer { second.shutdown() }
        #expect(!second.relayEnabled && second.heartbeats.states.isEmpty)
        #expect(try file.read().values["network.relay.enabled"] == "false")
    }

    @Test func profilesRequireMatchingPhoneAndAreDeletedOnRevocation() throws {
        let storage = InMemorySecureStorage()
        let profiles = RelayProfiles(storage: storage)
        let trust = TrustStore(storage: storage)
        _ = trust.localIdentity()
        trust.upsertPeer(phone)
        let rig = PowerRig(configFile: file, storage: storage)
        defer { stop(rig) }
        let app = rig.app
        let original = try file.read().data
        let config = try configuration()
        #expect(!app.relayEnabled)
        try app.configureRelay(config, for: phone)
        #expect(app.relayEndpoints[phone.id] == config.endpoint)
        #expect(app.relayStates[phone.id] == .disabled)
        #expect(try profiles.load(phone) == config)
        #expect(throws: CaffeinateCryptoError.self) { try profiles.load(otherIdentity) }
        #expect(throws: CaffeinateCryptoError.self) { try app.configureRelay(config, for: otherIdentity) }
        #expect(try file.read().data == original)
        let prefs = String(describing: rig.defaults.persistentDomain(forName: rig.domain))
        let report = String(decoding: try app.diagnostics.report(model: "test", osVersion: "test").json(), as: UTF8.self)
        for marker in [config.endpoint.absoluteString, config.token, config.secret] {
            #expect(!prefs.contains(marker) && !report.contains(marker))
        }
        app.forgetRelay(phone.id)
        #expect(try profiles.load(phone) == nil)
        #expect(app.relayEndpoints.isEmpty && app.pairedPeers.count == 1)
        try app.configureRelay(config, for: phone)
        app.revokePairedPeer(phone)
        #expect(try profiles.load(phone) == nil)
        #expect(app.pairedPeers.isEmpty && app.relayEndpoints.isEmpty)
        #expect(throws: CaffeinateCryptoError.self) { try app.configureRelay(config, for: phone) }
    }

    @Test func relaySwitchDoesNotEnableTCPOrChangePowerPolicy() throws {
        let rig = PowerRig(configFile: file)
        defer { stop(rig) }
        let app = rig.app
        let held = rig.held
        app.setRelayEnabled(true)
        #expect(try file.read().values["network.relay.enabled"] == "true")
        #expect(app.relayEnabled && app.relayStates.isEmpty && app.relayEndpoints.isEmpty)
        #expect(!app.lanServerEnabled && app.listeningPort == nil && app.activePairingPayload == nil)
        app.setRelayEnabled(false)
        #expect(try file.read().values["network.relay.enabled"] == "false")
        #expect(!app.relayEnabled && !app.lanServerEnabled)
        #expect(held == rig.held && rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func directPortIsLocalAndCannotSelectReservedPorts() throws {
        let rig = PowerRig(configFile: file) { $0.set(10, forKey: "caffeinate.fixedPort") }
        defer { stop(rig) }
        let original = try file.read().data
        #expect(rig.app.fixedPort == nil)
        rig.app.setFixedPort(65535)
        rig.app.setFixedPort(1023)
        #expect(rig.app.fixedPort == 65535 && rig.app.listeningPort == nil)
        #expect(rig.defaults.integer(forKey: "caffeinate.fixedPort") == 65535)
        rig.app.setFixedPort(nil)
        #expect(rig.app.fixedPort == nil)
        #expect(try file.read().data == original)
    }
}
