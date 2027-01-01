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

    @Test func hostedSetupRequiresCurrentPinsAndLeavesTheSavedRouteAlone() throws {
        let storage = InMemorySecureStorage()
        let trust = TrustStore(storage: storage)
        let mac = trust.localIdentity()
        let mobile = DeviceIdentity()
        let peer = PairedPeer(id: mobile.deviceId, name: "Test", identityPublicKey: mobile.publicKeyData)
        let changed = PairedPeer(id: peer.id, name: peer.name, identityPublicKey: phone.identityPublicKey)
        let host = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData)
        trust.upsertPeer(peer)
        let rig = PowerRig(configFile: file, storage: storage)
        defer { stop(rig) }
        let app = rig.app
        let previous = try configuration()
        try app.configureRelay(previous, for: peer)
        let hosted = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint, token: UUID().uuidString,
                                            secret: RelayConfiguration.generateSecret())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let code = try app.hostedRelaySetupCode(hosted, for: peer, now: now)
        #expect(try RelayConfiguration.fromHostedSetupCode(code, mac: host, phone: mobile, now: now) == hosted)
        #expect(throws: RelayError.self) { try app.hostedRelaySetupCode(previous, for: peer) }
        #expect(throws: CaffeinateCryptoError.self) { try app.hostedRelaySetupCode(hosted, for: changed) }
        #expect(try RelayProfiles(storage: storage).load(peer) == previous)
        #expect(!app.relayEnabled && !app.lanServerEnabled && app.activePairingURI == nil)
        try app.configureRelay(hosted, for: peer)
        #expect(try RelayProfiles(storage: storage).load(peer) == hosted)
        app.revokePairedPeer(peer)
        #expect(throws: CaffeinateCryptoError.self) { try app.hostedRelaySetupCode(hosted, for: peer) }
        #expect(throws: CaffeinateCryptoError.self) { try app.configureRelay(hosted, for: peer) }
    }

    @Test func hostedImportAcceptsOnlyAPrivateRelayTokenFile() throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let url = folder.appending(path: "relay.json")
        let token = UUID().uuidString
        func write(_ fields: [String: String], mode: Int = 0o600) throws {
            try JSONEncoder().encode(fields).write(to: url, options: .atomic)
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try write(["CAFFEINATE_RELAY_TOKEN": token])
        #expect(try AppState.importHostedRelayToken(from: url) == token)
        let link = folder.appending(path: "link.json")
        try files.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: RelayError.self) { try AppState.importHostedRelayToken(from: link) }
        try write(["CAFFEINATE_RELAY_TOKEN": token], mode: 0o644)
        #expect(throws: RelayError.self) { try AppState.importHostedRelayToken(from: url) }
        for value in [["CLOUDFLARE_API_TOKEN": token], ["CAFFEINATE_RELAY_TOKEN": "invalid"],
                      ["CAFFEINATE_RELAY_TOKEN": token, "APNS_PRIVATE_KEY": "unused"]] {
            try write(value)
            #expect(throws: RelayError.self) { try AppState.importHostedRelayToken(from: url) }
        }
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
