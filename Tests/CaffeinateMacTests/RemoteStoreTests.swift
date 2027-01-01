import CaffeinateCore
import Foundation
import Network
import Testing

/// Run the iPhone connection state machine against real TCP listeners. No
/// Bonjour discovery, Keychain, system lock requests, or haptics are involved.
@MainActor
struct RemoteStoreTests {
    @MainActor private final class Requests {
        var commands: [RemoteCommand] = []
        let (gate, release) = AsyncStream<Void>.makeStream()

        func record(_ command: RemoteCommand) async {
            commands.append(command)
            for await _ in gate {}
        }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<250 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CaffeinateClientError.commandTimedOut
    }

    private func nearby(_ peer: PairedPeer, _ server: CaffeinateServer) throws -> DiscoveredHost {
        let port = try #require(server.currentPort)
        return DiscoveredHost(id: peer.id.uuidString, serviceName: peer.name, deviceId: peer.id,
                              fingerprint: peer.fingerprint,
                              endpoint: .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port))))
    }

    @MainActor private final class Enrollment {
        let relay = RelayConfiguration.automaticHosted()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var requests = 0
        var replies = 0

        func request(declineFirst: Bool) async -> RelayConfiguration? {
            requests += 1
            let attempt = requests
            if attempt == 1 { for await _ in gate {} }
            replies += 1
            return declineFirst && attempt == 1 ? nil : relay
        }
    }

    enum EnrollmentScenario: CaseIterable { case pairing, reconnect, settings, background, unpair }

    @Test(arguments: EnrollmentScenario.allCases)
    func directSetupIsIndependentOfPairingAndOnlySavesForTheCurrentVisit(_ scenario: EnrollmentScenario) async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let enrollment = Enrollment()
        defer { enrollment.release.finish() }
        let server = CaffeinateServer(serverName: "Mac", trustStore: TrustStore(storage: rig.storage),
            advertiseBonjour: false, snapshotProvider: { sample }, commandHandler: { _, _ in (true, nil, sample) },
            callbacks: .init(hostedRelay: { _ in await enrollment.request(declineFirst: scenario == .reconnect) }))
        defer { server.stop() }
        try server.start(loopbackOnly: true)
        try await waitFor { server.currentPort != nil }
        let issued = server.beginPairingSession()
        let code = PairingPayload(serverId: issued.serverId, serverName: issued.serverName,
                                  serverIdentityPublicKey: issued.serverIdentityPublicKey,
                                  pairingSecret: issued.pairingSecret, hostHint: "127.0.0.1",
                                  portHint: issued.portHint, expiresAt: issued.expiresAt)
        let trust = TrustStore(storage: InMemorySecureStorage())
        let routes = RemoteRouteStore(storage: InMemorySecureStorage())
        let store = RemoteStore(clientName: "Phone", trustStore: trust, routeStorage: routes.storage,
                                browseBonjour: false, allowRelayConnections: false) { _ in }
        defer { store.disconnect() }
        let paired = await store.pair(rawCode: try code.toURIString())
        try #require(paired && store.currentRoute == .local)
        let mac = try #require(store.connectedPeer)
        try await waitFor { enrollment.requests == 1 }
        #expect(try routes.canRequestHostedRelay(for: mac))
        // A pending setup must not block the initial status or subsequent reads.
        await store.refreshStatus()
        #expect(store.snapshot?.deviceId == mac.id && enrollment.replies == 0)
        switch scenario {
        case .settings: try store.saveRoutes(try store.routeDraft(for: mac), for: mac)
        case .unpair: store.removePeer(mac)
        case .background: store.handleSceneEnteredBackground()
        case .pairing, .reconnect: break
        }
        enrollment.release.finish()
        try await waitFor { enrollment.replies == 1 }
        if scenario == .reconnect {
            store.disconnect()
            await store.connect(to: mac)
        }
        switch scenario {
        case .pairing, .reconnect:
            try await waitFor { (try? routes.load(mac).relay) == enrollment.relay }
            #expect(enrollment.requests == (scenario == .reconnect ? 2 : 1))
            #expect(store.currentRoute == .local && store.connectedPeer?.id == mac.id)
            #expect(store.contactAlerts.status(mac) == nil && store.errorMessage == nil)
            let report = String(decoding: try store.diagnostics.report(), as: UTF8.self)
            #expect(!report.contains(enrollment.relay.secret) && !report.contains("caff.o.ke"))
        case .settings:
            await store.refreshStatus()
            #expect(try !routes.canRequestHostedRelay(for: mac))
            #expect(try routes.load(mac) == .standard)
            #expect(store.currentRoute == .local && store.connectedPeer?.id == mac.id)
        case .background, .unpair:
            #expect(try routes.canRequestHostedRelay(for: mac))
            #expect(store.connectedPeer == nil)
            #expect((trust.peer(id: mac.id) == nil) == (scenario == .unpair))
        }
    }

    @Test func discoveryShowsOnlyNewMacsAndKeepsPairedEndpointsForRouting() {
        let trust = TrustStore(storage: InMemorySecureStorage())
        let peer = PairedPeer(id: UUID(), name: "Studio", identityPublicKey: DeviceIdentity().publicKeyData)
        trust.upsertPeer(peer)
        let store = RemoteStore(clientName: "Phone", trustStore: trust, routeStorage: InMemorySecureStorage(),
                                browseBonjour: false) { _ in }
        store.disconnect() // Stay on the workstation picker.
        func result(_ id: UUID?, _ fingerprint: String?, _ port: NWEndpoint.Port) -> DiscoveredHost {
            DiscoveredHost(id: id?.uuidString ?? "service-\(port)", serviceName: peer.name,
                           deviceId: id, fingerprint: fingerprint, endpoint: .hostPort(host: "127.0.0.1", port: port))
        }
        let paired = result(peer.id, peer.fingerprint, 4040)
        let alternate = result(peer.id, peer.fingerprint, 4041)
        let partial = result(nil, peer.fingerprint, 4042)
        let sameName = result(UUID(), "0000-1111-2222-3333", 4043)
        store.updateDiscovery([paired, alternate, partial])
        #expect(store.unpairedHosts.isEmpty && store.isPeerDiscovered(peer))
        #expect(store.discoveredHosts.first?.endpoint == paired.endpoint)
        store.updateDiscovery([sameName, paired, sameName])
        #expect(store.unpairedHosts == [sameName])
        store.removePeer(peer)
        #expect(store.unpairedHosts == [sameName, paired])
        store.updateDiscovery([])
        #expect(store.unpairedHosts.isEmpty && !store.isPeerDiscovered(peer))
    }

    @Test(arguments: [ClamshellStrategy.systemDisableSleep, .hybrid])
    func pairedPhoneCannotInitiateAdministratorStrategyOrWeakenItsProtection(_ strategy: ClamshellStrategy) async throws {
        let rig = PowerRig(bootstrap: false)
        let mac = AppState(defaults: rig.defaults, hostName: "Test Mac", storage: rig.storage, loopbackOnly: true,
                           monitor: rig.monitor, assertions: rig.assertions, keeper: rig.keeper,
                           workDisplays: rig.workDisplays, performance: rig.performance, sleep: rig.sleep,
                           requestLock: { false })
        let phone = CaffeinateClient(clientName: "Phone", trustStore: TrustStore(storage: InMemorySecureStorage()))
        defer { phone.disconnect(); mac.shutdown() }
        mac.bootstrap()
        mac.setLANServerEnabled(true)
        try await waitFor { mac.listeningPort != nil }
        let port = try #require(mac.listeningPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        mac.generatePairingCode()
        let code = try #require(mac.activePairingPayload)
        _ = try await phone.pair(using: code, endpoint: .hostPort(host: .ipv4(.loopback), port: port))

        let denied = try await phone.sendCommand(.setAwake(mode: .clamshellShield, duration: .minutes(15), strategy: strategy))
        await rig.sleep.waitUntilSettled()
        #expect(!denied.ok && denied.snapshot.clamshellStrategy == .virtualDisplayOnLock)
        #expect(mac.expiresAt == nil && rig.writes.isEmpty)
        // Selecting a strategy locally while in standard mode must not let a
        // later phone command activate it by omitting the strategy field.
        #expect(mac.setAwakeMode(.standard))
        mac.setClamshellStrategy(strategy)
        let implicit = try await phone.sendCommand(.setAwake(mode: .clamshellShield, duration: nil, strategy: nil))
        #expect(!implicit.ok && implicit.snapshot.awakeMode == .standard)
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes.isEmpty)

        #expect(mac.setAwakeMode(.clamshellShield, strategy: strategy))
        await rig.sleep.waitUntilSettled()
        let protection = try await phone.sendCommand(.setAutoRevertOnBattery(false))
        #expect(!protection.ok && protection.snapshot.autoRevertOnBattery)
        #expect(rig.writes == [true])
        let release = try await phone.sendCommand(.setAwake(mode: .standard, duration: nil, strategy: nil))
        await rig.sleep.waitUntilSettled()
        #expect(release.ok && !release.snapshot.clamshellStrategy.usesSystemDisableSleep)
        #expect(rig.writes == [true, false] && rig.disabled == false && mac.autoRevertOnBattery)
        let ordinary = try await phone.sendCommand(.setAutoRevertOnBattery(false))
        #expect(ordinary.ok && !ordinary.snapshot.autoRevertOnBattery)
    }

    @Test func multipleWorkstationsRequireSelectionAndNeverShareControls() async throws {
        let a = PowerRig(), b = PowerRig()
        defer { a.app.shutdown(); b.app.shutdown() }
        let phoneTrust = TrustStore(storage: InMemorySecureStorage())
        let phone = phoneTrust.localIdentity()
        let store = RemoteStore(clientName: "Phone", trustStore: phoneTrust, routeStorage: InMemorySecureStorage(),
                                browseBonjour: false) { _ in }
        defer { store.disconnect() }
        var servers: [CaffeinateServer] = []
        defer { servers.forEach { $0.stop() } }
        var macs: [PairedPeer] = []
        var calls: [Requests] = []
        for rig in [a, b] {
            let trust = TrustStore(storage: rig.storage)
            let mac = trust.localIdentity()
            let sample = rig.app.snapshot
            let requests = Requests()
            requests.release.finish()
            calls.append(requests)
            let server = CaffeinateServer(serverName: "Same Mac Name", trustStore: trust, advertiseBonjour: false,
                snapshotProvider: { sample },
                commandHandler: { command, _ in
                    await requests.record(command)
                    return (true, nil, sample)
                })
            try server.start(loopbackOnly: true)
            servers.append(server)
            try await waitFor { server.currentPort != nil }
            let paired = await store.pair(rawCode: try server.beginPairingSession().toURIString(),
                                          overrideHost: "127.0.0.1", overridePort: server.currentPort)
            try #require(paired)
            macs.append(try #require(phoneTrust.peer(id: mac.deviceId)))
            #expect(trust.peer(id: phone.deviceId)?.identityPublicKey == phone.publicKeyData)
        }
        try #require(store.pairedPeers.count == 2)
        #expect(store.snapshot?.deviceId == macs[1].id)
        await store.lockMacScreen(on: macs[0].id)
        #expect(calls[0].commands == [.getStatus] && calls[1].commands == [.getStatus])
        store.disconnect()
        let restarted = RemoteStore(clientName: "Phone", trustStore: phoneTrust, routeStorage: InMemorySecureStorage(),
                                    browseBonjour: false) { _ in }
        defer { restarted.disconnect() }
        let hostA = try nearby(macs[0], servers[0])
        let hostB = try nearby(macs[1], servers[1])
        restarted.updateDiscovery([hostB, hostA])
        await Task.yield()
        #expect(restarted.connectionState == .disconnected)
        await restarted.connect(to: macs[0])
        try #require(restarted.snapshot?.deviceId == macs[0].id)
        restarted.updateDiscovery([hostB])
        restarted.removePeer(macs[1])
        #expect(restarted.pairedPeers.map(\.id) == [macs[0].id])
        #expect(restarted.connectedPeer?.id == macs[0].id)
        await restarted.setAwake(on: macs[0].id, mode: .standard)
        #expect(calls[0].commands.count == 3 && calls[1].commands.count == 1)

        // A second installation can trust both Macs at once. Revoking it on
        // one workstation must not drop either of the two unrelated pairings.
        let secondTrust = TrustStore(storage: InMemorySecureStorage())
        let second = RemoteStore(clientName: "Phone", trustStore: secondTrust, routeStorage: InMemorySecureStorage(),
                                 browseBonjour: false) { _ in }
        defer { second.disconnect() }
        for server in servers.reversed() {
            let paired = await second.pair(rawCode: try server.beginPairingSession().toURIString(),
                                           overrideHost: "127.0.0.1", overridePort: server.currentPort)
            try #require(paired)
        }
        #expect(second.pairedPeers.count == 2)
        try #require(servers[0].connectedPeers.count == 2)
        servers[0].revokePeer(id: secondTrust.localIdentity().deviceId)
        try await waitFor { second.connectedPeer == nil }
        #expect(servers[0].connectedPeers.map(\.id) == [phone.deviceId])
        await restarted.refreshStatus()
        #expect(restarted.snapshot?.deviceId == macs[0].id)
        second.updateDiscovery([hostB])
        await second.connect(to: macs[1])
        #expect(second.snapshot?.deviceId == macs[1].id)
        #expect(servers[1].connectedPeers.map(\.id) == [secondTrust.localIdentity().deviceId])
    }

    @Test(arguments: [RemoteRoute.automatic, .privateNetwork])
    func localDiscoveryRestoresOnlyAutomaticConnections(_ mode: RemoteRoute) async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let trust = TrustStore(storage: rig.storage)
        let phoneTrust = TrustStore(storage: InMemorySecureStorage())
        let phone = phoneTrust.localIdentity(), mac = trust.localIdentity()
        let peer = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData)
        phoneTrust.upsertPeer(peer)
        trust.upsertPeer(PairedPeer(id: phone.deviceId, name: "Phone", identityPublicKey: phone.publicKeyData))
        let requests = Requests()
        requests.release.finish()
        func server(acceptsStatus: Bool = true) -> CaffeinateServer {
            CaffeinateServer(serverName: "Mac", trustStore: trust, advertiseBonjour: false, snapshotProvider: { sample },
                commandHandler: { command, _ in
                    await requests.record(command)
                    return (acceptsStatus, nil, sample)
                })
        }
        let direct = server(), local = server()
        defer { direct.stop(); local.stop() }
        try direct.start(loopbackOnly: true)
        try local.start(loopbackOnly: true)
        try await waitFor { direct.currentPort != nil && local.currentPort != nil }
        let store = RemoteStore(clientName: "Phone", trustStore: phoneTrust, routeStorage: InMemorySecureStorage(),
                                browseBonjour: false) { _ in }
        defer { store.disconnect() }
        var draft = RemoteRouteDraft()
        draft.useDirect = true
        draft.host = "127.0.0.1"
        draft.port = String(try #require(direct.currentPort))
        draft.mode = mode
        try store.saveRoutes(draft, for: peer)
        await store.connect(to: peer)
        try #require(store.currentRoute == .privateNetwork && store.snapshot?.deviceId == peer.id)
        await store.setAwake(on: peer.id, mode: .standard)
        if mode == .automatic {
            let unusable = server(acceptsStatus: false)
            defer { unusable.stop() }
            try unusable.start(loopbackOnly: true)
            try await waitFor { unusable.currentPort != nil }
            store.updateDiscovery([try nearby(peer, unusable)])
            try await waitFor { requests.commands.count == 3 && unusable.connectedPeers.isEmpty }
            #expect(store.currentRoute == .privateNetwork && store.snapshot?.deviceId == peer.id)
            #expect(!direct.connectedPeers.isEmpty)
            store.updateDiscovery([])
        }
        store.updateDiscovery([try nearby(peer, local)])
        if mode == .automatic {
            try await waitFor { store.currentRoute == .local && store.connectedPeer?.id == peer.id }
            try await waitFor { direct.connectedPeers.isEmpty }
            #expect(requests.commands.count == 4 && requests.commands.last == .getStatus)
        } else {
            try await Task.sleep(for: .milliseconds(350))
            #expect(store.currentRoute == .privateNetwork && local.connectedPeers.isEmpty)
            #expect(requests.commands.count == 2)
        }
    }

    /// Opt-in only. Exercise both application controllers with no prepared
    /// relay credentials, no Bonjour announcements and no real power actions.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CAFFEINATE_TEST_PUBLIC_ISSUE"] == "1"))
    func automaticPairingUsesHostedRouteWhenDirectListenerStops() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = ConfigFile(url: folder.appending(path: "config.jsonc"))
        let rig = PowerRig(bootstrap: false)
        rig.defaults.set(true, forKey: "caffeinate.lanServerEnabled")
        let mac = AppState(defaults: rig.defaults, hostName: "Simulated Mac", configFile: file,
                           storage: rig.storage, loopbackOnly: true, monitor: rig.monitor,
                           assertions: rig.assertions, keeper: rig.keeper, workDisplays: rig.workDisplays,
                           performance: rig.performance, sleep: rig.sleep, requestLock: { false })
        let phoneTrust = TrustStore(storage: InMemorySecureStorage())
        let routes = RemoteRouteStore(storage: InMemorySecureStorage())
        let phone = RemoteStore(clientName: "Simulated phone", trustStore: phoneTrust,
                                routeStorage: routes.storage, browseBonjour: false) { _ in }
        defer { phone.disconnect(); mac.shutdown() }
        mac.bootstrap()
        try await waitFor { mac.listeningPort != nil }
        mac.generatePairingCode()
        // Keep even the last-known address on loopback after discovery is lost.
        let payload = try #require(mac.activePairingPayload)
        let code = PairingPayload(serverId: payload.serverId, serverName: payload.serverName,
                                  serverIdentityPublicKey: payload.serverIdentityPublicKey,
                                  pairingSecret: payload.pairingSecret, hostHint: "127.0.0.1",
                                  portHint: payload.portHint, expiresAt: payload.expiresAt)
        let paired = await phone.pair(rawCode: try code.toURIString())
        try #require(paired && phone.currentRoute == .local)
        let peer = try #require(phone.connectedPeer)
        let id = phoneTrust.localIdentity().deviceId
        try await waitFor { (try? routes.load(peer).relay?.isAutomaticHosted) == true }
        for _ in 0..<200 where mac.relayStates[id] != .waiting {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(mac.relayStates[id] == .waiting)
        #expect(mac.heartbeats.states.isEmpty && phone.contactAlerts.status(peer) == nil)
        mac.setLANServerEnabled(false)
        for _ in 0..<250 where phone.currentRoute != .relay || phone.connectedPeer == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(phone.currentRelayHost == "caff.o.ke" && phone.connectedPeer?.id == peer.id)
        await phone.refreshStatus()
        #expect(phone.snapshot?.deviceId == peer.id && mac.listeningPort == nil)
        let mobile = try #require(mac.pairedPeers.first)
        mac.revokePairedPeer(mobile)
        #expect(mac.relayStates[id] == nil && mac.pairedPeers.isEmpty)
        #expect(try RelayProfiles(storage: rig.storage).entry(mobile) == nil)
    }

    /// Opt in explicitly. Both device identities are temporary. The first
    /// endpoint is a stopped local listener and receives only synthetic data.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CAFFEINATE_HOSTED_TEST_FILE"] != nil))
    func unavailableRelayFallsThroughToHostedThenReturnsToLAN() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CAFFEINATE_HOSTED_TEST_FILE"])
        let json = try Data(contentsOf: URL(fileURLWithPath: path))
        let credentials = try JSONDecoder().decode([String: String].self, from: json)
        let config = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint,
            token: try #require(credentials["CAFFEINATE_RELAY_TOKEN"]), secret: RelayConfiguration.generateSecret())
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let trust = TrustStore(storage: rig.storage), phoneTrust = TrustStore(storage: InMemorySecureStorage())
        let mac = trust.localIdentity(), phone = phoneTrust.localIdentity()
        let peer = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData)
        let client = PairedPeer(id: phone.deviceId, name: "Phone", identityPublicKey: phone.publicKeyData)
        trust.upsertPeer(client)
        phoneTrust.upsertPeer(peer)
        let calls = Requests()
        calls.release.finish()
        let (registered, signal) = AsyncStream<Void>.makeStream()
        let server = CaffeinateServer(serverName: "Mac", trustStore: trust, advertiseBonjour: false,
            snapshotProvider: { sample }, commandHandler: { command, _ in
                await calls.record(command)
                return (true, nil, sample)
            }, callbacks: .init(onRelayStateChanged: { _, state in
                if state == .waiting { signal.finish() }
            }))
        defer { server.stop() }
        try server.start(loopbackOnly: true)
        try await waitFor { server.currentPort != nil }
        let stopped = try #require(server.currentPort)
        server.stopListening()
        try server.configureRelays([RelayRoute(configuration: config)], for: client.id)
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            signal.finish()
        }
        for await _ in registered {}
        timeout.cancel()
        let storage = InMemorySecureStorage()
        try RemoteRouteStore(storage: storage).seedLegacyRelay(config, for: peer)
        let store = RemoteStore(clientName: "Test Phone", trustStore: phoneTrust, routeStorage: storage,
                                browseBonjour: false) { _ in }
        defer { store.disconnect() }
        var draft = try store.routeDraft(for: peer)
        draft.addRelay()
        draft.relays[0].endpoint = "wss://127.0.0.1:\(stopped)/v1/relay"
        draft.relays[0].token = UUID().uuidString
        draft.relays[0].secret = RelayConfiguration.generateSecret()
        try store.saveRoutes(draft, for: peer)
        await store.connect(to: peer)
        try #require(store.currentRelayHost == "caff.o.ke" && store.snapshot?.deviceId == peer.id)
        #expect(store.diagnostics.entries.filter { $0.event == .connection && $0.outcome == .started }.count == 2)
        try server.start(loopbackOnly: true)
        try await waitFor { server.currentPort != nil }
        store.updateDiscovery([try nearby(peer, server)])
        try await waitFor { store.currentRoute == .local && store.connectedPeer?.id == peer.id }
        #expect(store.currentRelayHost == nil && calls.commands == [.getStatus, .getStatus])
        store.updateDiscovery([])
        server.stopListening()
        for _ in 0..<200 where store.currentRelayHost != "caff.o.ke" || store.connectedPeer == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(store.currentRelayHost == "caff.o.ke" && store.connectedPeer?.id == peer.id)
        #expect(calls.commands == [.getStatus, .getStatus, .getStatus])
    }

    @Test(arguments: [false, true])
    func automaticRouteOnlyFallsBackAfterTransportFailure(authenticationFailure: Bool) async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let macTrust = TrustStore(storage: rig.storage)
        let phoneTrust = TrustStore(storage: InMemorySecureStorage())
        let phone = phoneTrust.localIdentity()
        let mac = macTrust.localIdentity()
        macTrust.upsertPeer(PairedPeer(id: phone.deviceId, name: "Phone", identityPublicKey: phone.publicKeyData))

        let requests = Requests()
        defer { requests.release.finish() }
        func server(using trust: TrustStore) -> CaffeinateServer {
            CaffeinateServer(serverName: "Mac", trustStore: trust, advertiseBonjour: false,
                snapshotProvider: { sample },
                commandHandler: { command, _ in
                    await requests.record(command)
                    return (true, nil, sample)
                })
        }

        let local = server(using: TrustStore(storage: InMemorySecureStorage()))
        let direct = server(using: macTrust)
        defer { local.stop(); direct.stop() }
        try local.start(loopbackOnly: true)
        try direct.start(loopbackOnly: true)
        try await waitFor { local.currentPort != nil && direct.currentPort != nil }
        let oldPort = try #require(local.currentPort)
        let privatePort = try #require(direct.currentPort)
        if !authenticationFailure { local.stopListening() }
        let peer = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData,
                              lastHost: "127.0.0.1", lastPort: oldPort)
        phoneTrust.upsertPeer(peer)
        let storage = InMemorySecureStorage()
        let store = RemoteStore(clientName: "Phone", trustStore: phoneTrust, routeStorage: storage) { _ in }
        defer { store.disconnect() }
        var draft = RemoteRouteDraft()
        draft.useDirect = true
        draft.host = "127.0.0.1"
        draft.port = String(privatePort)
        try store.saveRoutes(draft, for: peer)
        let connect = Task { await store.connect(to: peer) }
        if authenticationFailure {
            try await waitFor { store.errorMessage != nil || !requests.commands.isEmpty }
            #expect(store.connectedPeer == nil && store.snapshot == nil && !store.retrying)
            #expect(requests.commands.isEmpty && direct.connectedPeers.isEmpty)
            #expect(store.errorMessage != nil)
            return
        }

        try await waitFor { !requests.commands.isEmpty }
        #expect(store.currentRoute == .privateNetwork)
        #expect(store.snapshot == nil && store.connectedPeer == nil)
        await store.lockMacScreen(on: peer.id)
        #expect(requests.commands == [.getStatus])
        requests.release.finish()
        await connect.value
        #expect(store.connectedPeer?.id == peer.id && store.snapshot?.deviceId == peer.id)
        #expect(phoneTrust.peer(id: peer.id)?.lastPort == oldPort)
        store.handleSceneEnteredBackground()
        #expect(store.connectedPeer == nil && store.snapshot == nil && store.currentRoute == nil)
        #expect(store.lastReport?.deviceID == peer.id)
        await store.connect(to: peer)
        #expect(requests.commands == [.getStatus])
        store.removePeer(peer)
        #expect(store.lastReport == nil && store.pairedPeers.isEmpty)
        #expect(try RemoteRouteStore(storage: storage).load(peer) == .standard)
    }

    @Test func interruptedCommandIsUnknownAndExportContainsNoPeerOrInput() async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let trust = TrustStore(storage: rig.storage)
        let requests = Requests()
        let server = CaffeinateServer(serverName: "Example-Private-Host", trustStore: trust,
            advertiseBonjour: false, snapshotProvider: { sample }, commandHandler: { command, _ in
                if command != .getStatus { await requests.record(command) }
                return (true, nil, sample)
            })
        defer { requests.release.finish(); server.stop() }
        try server.start(loopbackOnly: true)
        try await waitFor { server.currentPort != nil }
        let log = PhoneDiagnostics()
        let store = RemoteStore(clientName: "Example-Private-Phone", trustStore: TrustStore(storage: InMemorySecureStorage()),
                                routeStorage: InMemorySecureStorage(), browseBonjour: false, diagnostics: log) { _ in }
        defer { store.disconnect() }
        let payload = server.beginPairingSession()
        let code = try payload.toURIString()
        let paired = await store.pair(rawCode: code, overrideHost: "127.0.0.1", overridePort: server.currentPort)
        try #require(paired)
        let send = Task { await store.setAwake(on: sample.deviceId, mode: .standard) }
        try await waitFor { requests.commands.count == 1 }
        store.handleSceneEnteredBackground()
        requests.release.finish()
        await send.value
        let changes = log.entries.filter { $0.event == .awake }
        #expect(changes.map(\.outcome) == [.started, .unknown])
        #expect(changes.last?.reason == .closed && changes.last?.route == .privateNetwork)
        let report = String(decoding: try log.report(), as: UTF8.self)
        for value in [code, payload.fingerprint, payload.serverId.uuidString, "Example-Private-", "127.0.0.1",
                      payload.pairingSecret.base64EncodedString(), payload.serverIdentityPublicKey.base64EncodedString()] {
            #expect(!report.contains(value))
        }
    }
}
