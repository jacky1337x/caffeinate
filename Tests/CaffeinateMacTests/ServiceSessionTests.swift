import AppKit
import Network
import CaffeinateCore
import Testing

@MainActor
struct ServiceSessionTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: directory.appending(path: "config.jsonc")) }
    private var rig: PowerRig { PowerRig(configFile: file, bootstrap: false) }
    private let selection = UUID()

    private func removeDirectory() { try? FileManager.default.removeItem(at: directory) }

    private func service(_ rig: PowerRig) -> ServiceSession {
        ServiceSession { requested in
            guard requested == selection else { throw SessionLease.Failure.unavailable }
            return try SessionRuntime(lease: SessionLease(directory: directory), state: rig.app, center: NotificationCenter())
        }
    }

    private func reserve() throws -> SessionLease { try SessionLease(directory: directory, markRunning: false) }

    private func run(_ session: ServiceSession, _ action: ServiceRequest.Action, version: Int = 1) async throws -> ServiceReply {
        let payload = try JSONEncoder().encode(ServiceRequest(version: version, action: action))
        return try JSONDecoder().decode(ServiceReply.self, from: await session.handle(payload))
    }

    private func statusFromCLI() async throws -> LocalStatus? {
        let url = file.url
        return try await Task.detached {
            let data = try LocalControlClient.request(JSONEncoder().encode(ControlRequest(action: .status)), configURL: url)
            return try JSONDecoder().decode(ControlReply.self, from: data).status
        }.value
    }

    @Test func detachedInterfacePreservesTimerDisplayAndCommandSocketUntilConfirmedQuit() async throws {
        let rig = rig
        let session = service(rig)
        let endpoint = NSXPCListener.anonymous()
        let requirement = try SessionPeer.currentRequirement()
        let server = SessionListener(listener: endpoint, requirement: requirement) { await session.handle($0) }
        server.start()
        defer { server.stop(); session.finish(); removeDirectory() }
        func interface() -> ServiceClient {
            ServiceClient(selection: selection) {
                SessionConnection(endpoint: endpoint.endpoint, requirement: requirement)
            }
        }
        let first = interface()
        await first.connect(startIfNeeded: true)
        try #require(first.connected)
        await first.perform(.strategy(.virtualDisplayAlways))
        await first.perform(.mode(.clamshellShield, .minutes(30)))
        await first.perform(.displayAwake(true))
        #expect(first.problem == nil)
        let deadline = try #require(first.snapshot?.status.expiresAt)
        let assertions = rig.held
        #expect(!assertions.isEmpty && rig.created == 1)
        first.detach()
        #expect(!first.connected && rig.held == assertions)
        #expect(throws: SessionLease.Failure.inUse) { try reserve() }
        let report = try await statusFromCLI()
        #expect(report?.expiresAt == deadline && report?.mode == .clamshellShield)
        #expect(report?.resources["display"]?.active == true)
        rig.send(ac: false, locked: true)
        #expect(!rig.app.isVirtualDisplayActive && !rig.app.isSystemAssertionActive)
        let reopened = interface()
        await reopened.connect(startIfNeeded: true)
        #expect(reopened.connected && reopened.snapshot?.status.acPower == false)
        #expect(reopened.snapshot?.status.expiresAt == deadline && rig.created == 1)
        rig.send(ac: true, locked: true)
        await reopened.refresh()
        #expect(reopened.snapshot?.status.locked == true && rig.created == 2)
        #expect(await reopened.quit())
        #expect(!reopened.connected && session.finished && rig.held.isEmpty && !rig.app.isVirtualDisplayActive)
        #expect(rig.app.expiresAt == nil && rig.writes.isEmpty)
        #expect(try !reserve().interrupted)
        await #expect(throws: (any Error).self) { try await statusFromCLI() }
    }

    @Test func readsAndStaleMessagesCanNeverRelaunchOrControlAnOwner() async throws {
        let rig = rig
        let session = service(rig)
        defer { session.finish(); removeDirectory() }
        let old = UUID()
        _ = await session.handle(Data([0]))
        _ = await session.handle(Data(count: 8193))
        _ = try await run(session, .attach(selection), version: 2)
        _ = try await run(session, .attach(UUID()))
        _ = try await run(session, .perform(old, .lock))
        _ = try await run(session, .status(old))
        _ = try await run(session, .quit(old))
        #expect(session.idle && rig.held.isEmpty && rig.lockRequests == 0)
        guard case let .current(id, _, _) = try await run(session, .attach(selection)) else {
            Issue.record("Could not start session")
            return
        }
        _ = try await run(session, .perform(old, .lock))
        _ = try await run(session, .quit(old))
        _ = try await run(session, .perform(id, .strategy(.hybrid)))
        _ = try await run(session, .perform(id, .mode(.standard, .minutes(-1))))
        #expect(rig.app.expiresAt == nil && rig.lockRequests == 0 && !session.ending)
        #expect(!rig.app.clamshellStrategy.usesSystemDisableSleep && rig.writes.isEmpty)
        _ = try await run(session, .quit(id))
        _ = try await run(session, .attach(selection))
        _ = try await run(session, .perform(id, .lock))
        #expect(session.finished && rig.held.isEmpty && rig.lockRequests == 0)
    }

    @Test func authorizationFailureBlocksCommandsAndUnregisterUntilRestored() async throws {
        let rig = rig
        let session = service(rig)
        defer { session.finish(); removeDirectory() }
        let channel = TestChannel(session)
        let first = ServiceClient(selection: selection) { channel }
        let second = ServiceClient(selection: selection) { TestChannel(session) }
        var actual = StartupSettings.Status.enabled
        var changes = 0
        let registration = ServiceRegistration(defaults: rig.defaults, read: { actual }, change: { _ in
            changes += 1
            #expect(throws: SessionLease.Failure.inUse) { try reserve() }
            actual = .off
        })
        await first.connect(startIfNeeded: true)
        await second.connect(startIfNeeded: true)
        rig.app.setClamshellStrategy(.hybrid)
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true])
        rig.delayNextWrite = true
        rig.deny = true
        let disabling = Task { await first.endSession(registration, unregister: true, reserve: reserve) }
        try await rig.waitForWrite()
        await second.perform(.lock)
        #expect(rig.lockRequests == 0 && !second.connected)
        #expect(!(await second.endSession(registration, unregister: true, reserve: reserve)))
        rig.pausedWrite?.resume()
        #expect(!(await disabling.value))
        #expect(changes == 0 && first.connected && first.problem != nil)
        #expect(first.snapshot?.status.sleepRestorePending == true && rig.held.isEmpty)
        rig.deny = false
        #expect(await first.endSession(registration, unregister: true, reserve: reserve))
        #expect(changes == 1 && session.finished && rig.writes == [true, false, false])
    }

    @Test func droppedLockReplyIsUnknownAndReconnectionNeverReplaysIt() async throws {
        let rig = rig
        let session = service(rig)
        defer { session.finish(); removeDirectory() }
        let pipe = TestChannel(session)
        let client = ServiceClient(selection: selection) { pipe }
        await client.connect(startIfNeeded: true)
        rig.app.setCLIEnabled(false)
        await client.perform(.mode(.standard, .minutes(10)))
        let deadline = try #require(client.snapshot?.status.expiresAt)
        pipe.dropNextReply = true
        await client.perform(.lock)
        #expect(rig.lockRequests == 1 && !client.connected && client.problem != nil)
        await client.refresh()
        await client.perform(.lock)
        #expect(!client.connected && client.snapshot?.status.expiresAt == deadline)
        await client.connect(startIfNeeded: false)
        #expect(client.connected && client.snapshot?.status.expiresAt == deadline && rig.lockRequests == 1)
        await client.perform(.cancelTimer)
        #expect(rig.app.expiresAt == nil && client.problem == nil)
        #expect(await client.quit())
    }

    @Test func registrationRequiresExplicitOptInAndSystemApprovalAndPreservesExitMarker() async throws {
        defer { removeDirectory() }
        do { _ = try SessionLease(directory: directory) }
        let lease = try reserve()
        let rig = rig
        var actual = StartupSettings.Status.enabled
        var denied = true
        let service = ServiceRegistration(defaults: rig.defaults, read: { actual }, change: { enabled in
            if denied { throw SessionLease.Failure.unavailable }
            actual = enabled ? .needsApproval : .off
        })
        service.refresh()
        #expect(service.activeSelection == nil)
        actual = .off
        #expect(!(await service.setEnabled(true, whileHolding: lease)))
        #expect(service.problem != nil && service.selection == nil)
        denied = false
        #expect(await service.setEnabled(true, whileHolding: lease))
        #expect(service.selection != nil && service.activeSelection == nil && service.status == .needsApproval)
        actual = .enabled
        service.refresh()
        #expect(service.activeSelection != nil)
        let next = ServiceRegistration(defaults: rig.defaults, read: { actual }, change: { _ in })
        next.refresh()
        #expect(next.activeSelection == service.activeSelection)
        actual = .needsApproval
        next.refresh()
        #expect(next.activeSelection == nil)
        #expect(await service.setEnabled(false, whileHolding: lease))
        #expect(service.selection == nil && actual == .off)
        #expect(try Data(contentsOf: directory.appending(path: "session.lock")) == Data([1]))
    }

    @Test func lostQuitReplyCannotRestartPowerOnReconnect() async throws {
        let rig = rig
        let original = service(rig)
        let replacement = service(rig)
        defer { original.finish(); replacement.finish(); removeDirectory() }
        let first = TestChannel(original)
        var active = first
        let client = ServiceClient(selection: selection) { active }
        await client.connect(startIfNeeded: true)
        await client.perform(.mode(.standard, .minutes(30)))
        first.dropNextReply = true
        #expect(!(await client.quit()))
        #expect(original.finished && rig.held.isEmpty && rig.app.expiresAt == nil)
        active = TestChannel(replacement)
        await client.connect(startIfNeeded: false)
        #expect(client.inactive && !client.connected && replacement.idle)
        #expect(try !reserve().interrupted)
        let registration = ServiceRegistration(defaults: rig.defaults, makeRecovery: { _ in rig.sleep },
                                                read: { .enabled }, change: { _ in Issue.record("Unexpected unregister") })
        #expect(await client.endSession(registration, unregister: false, reserve: reserve))
        #expect(replacement.idle && rig.writes.isEmpty)
    }

    @Test(arguments: [true, false])
    func disconnectedStopRequiresRecoveryBeforeClearingTimer(unregister: Bool) async throws {
        defer { removeDirectory() }
        do { _ = try SessionLease(directory: directory) }
        let rig = rig
        rig.defaults.set(true, forKey: "caffeinate.sleepDisabledByApp")
        rig.defaults.set(Date.distantFuture, forKey: "caffeinate.expiresAt")
        rig.defaults.set("standard", forKey: "caffeinate.timedMode")
        rig.disabled = true
        rig.deny = true
        var registered = true
        let registration = ServiceRegistration(defaults: rig.defaults, makeRecovery: { _ in rig.sleep },
            read: { registered ? .enabled : .off }, change: { enabled in
                #expect(rig.disabled == false)
                #expect(throws: SessionLease.Failure.inUse) { try reserve() }
                registered = enabled
            })
        let client = ServiceClient(selection: selection) { throw SessionTransportError.disconnected }
        #expect(!(await client.endSession(registration, unregister: unregister, reserve: reserve)))
        #expect(rig.writes == [false] && rig.disabled == true && registered && client.problem != nil)
        #expect(try reserve().interrupted)
        #expect(rig.defaults.object(forKey: "caffeinate.expiresAt") != nil)
        rig.deny = false
        #expect(await client.endSession(registration, unregister: unregister, reserve: reserve))
        #expect(registered == !unregister && rig.writes == [false, false] && rig.disabled == false)
        #expect(rig.defaults.object(forKey: "caffeinate.expiresAt") == nil)
        #expect(rig.defaults.object(forKey: "caffeinate.timedMode") == nil)
        #expect(try !reserve().interrupted)
    }

    @Test func interruptionAloneDoesNotAuthorizeAnAdministratorWrite() async throws {
        defer { removeDirectory() }
        do { _ = try SessionLease(directory: directory) }
        let rig = rig
        rig.disabled = true
        rig.defaults.set(selection.uuidString, forKey: ServiceRegistration.preference)
        var actual = StartupSettings.Status.enabled
        let registration = ServiceRegistration(defaults: rig.defaults, makeRecovery: { _ in rig.sleep },
            read: { actual }, change: { _ in
                actual = .unavailable
                throw SessionLease.Failure.unavailable
            })
        let client = ServiceClient(selection: selection) { throw SessionTransportError.disconnected }
        #expect(!(await client.endSession(registration, unregister: true, reserve: reserve)))
        #expect(registration.problem != nil && registration.selection == selection)
        #expect(rig.disabled == true && rig.writes.isEmpty)
        #expect(try !reserve().interrupted)
    }

    @Test func pairedPhoneControlsTheSameSessionWhileInterfaceIsGone() async throws {
        let rig = rig
        let main = TrustStore(storage: rig.storage)
        let mac = main.localIdentity()
        let mobile = TrustStore(storage: InMemorySecureStorage())
        let phone = mobile.localIdentity()
        main.upsertPeer(PairedPeer(id: phone.deviceId, name: "Phone", identityPublicKey: phone.publicKeyData))
        let peer = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData)
        mobile.upsertPeer(peer)
        let session = ServiceSession { _ in
            let lease = try SessionLease(directory: directory)
            let state = AppState(defaults: rig.defaults, configFile: file, storage: rig.storage,
                                 owner: .service, loopbackOnly: true, monitor: rig.monitor,
                                 assertions: rig.assertions, keeper: rig.keeper, workDisplays: rig.workDisplays,
                                 performance: rig.performance, sleep: rig.sleep, requestLock: {
                                     rig.lockRequests += 1
                                     return true
                                 })
            return SessionRuntime(lease: lease, state: state, center: NotificationCenter())
        }
        rig.defaults.set(true, forKey: "caffeinate.lanServerEnabled")
        let client = ServiceClient(selection: selection) { TestChannel(session) }
        let remote = CaffeinateClient(clientName: "Phone", trustStore: mobile)
        defer { remote.disconnect(); session.finish(); removeDirectory() }
        await client.connect(startIfNeeded: true)
        for _ in 0..<200 where client.snapshot?.listeningPort == nil {
            try await Task.sleep(for: .milliseconds(10))
            await client.refresh()
        }
        let port = try #require(client.snapshot?.listeningPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        #expect(client.snapshot?.paired == 1)
        _ = try await remote.connect(to: peer, endpoint: .hostPort(host: .ipv4(.loopback), port: port))
        client.detach()
        let response = try await remote.sendCommand(.setAwake(mode: .standard, duration: .minutes(15), strategy: nil))
        #expect(response.ok && response.snapshot.awakeMode == .standard && response.snapshot.deviceId == mac.deviceId)
        let lock = try await remote.sendCommand(.lockScreen)
        #expect(lock.ok && !lock.snapshot.isScreenLocked && rig.lockRequests == 1)
        rig.send(ac: true, locked: true)
        let confirmed = try await remote.sendCommand(.getStatus)
        #expect(confirmed.snapshot.isScreenLocked)
        let report = try await statusFromCLI()
        #expect(report?.owner == .service && report?.mode == .standard && report?.expiresAt != nil)
        await client.connect(startIfNeeded: false)
        #expect(client.snapshot?.connected == 1 && client.snapshot?.status.locked == true)
        #expect(client.snapshot?.status.expiresAt == report?.expiresAt && rig.lockRequests == 1)
        #expect(await client.quit())
        #expect(rig.held.isEmpty)
        await #expect(throws: (any Error).self) { try await remote.sendCommand(.getStatus, timeoutSeconds: 1) }
    }

    @Test func unsavedRevocationIsVisibleAndCanBeRetriedByNextOwner() async throws {
        let rig = rig
        let primary = try TrustStore(validating: rig.storage, defaults: rig.defaults, allowCreation: true)
        try primary.prepareIdentity()
        let phone = PairedPeer(id: UUID(), name: "Test phone", identityPublicKey: DeviceIdentity().publicKeyData)
        primary.upsertPeer(phone)
        let storage = ReadOnlyPeers(storage: rig.storage)
        let first = try TrustStore(validating: storage, defaults: rig.defaults, allowCreation: true)
        first.removePeer(id: phone.id)
        #expect(first.hasUnsavedRevocations)
        let session = ServiceSession { _ in
            let lease = try SessionLease(directory: directory)
            let state = AppState(defaults: rig.defaults, configFile: file, storage: storage, owner: .service,
                                 loopbackOnly: true, monitor: rig.monitor, assertions: rig.assertions,
                                 keeper: rig.keeper, workDisplays: rig.workDisplays, performance: rig.performance,
                                 sleep: rig.sleep, requestLock: { false })
            return SessionRuntime(lease: lease, state: state, center: NotificationCenter())
        }
        defer { session.finish(); removeDirectory() }
        let client = ServiceClient(selection: selection) { TestChannel(session) }
        await client.connect(startIfNeeded: true)
        #expect(client.snapshot?.status.revocationPending == true && client.snapshot?.paired == 0)
        #expect(try await statusFromCLI()?.revocationPending == true)
        await client.perform(.retryRevocations)
        #expect(client.problem != nil)
        storage.allowWrites()
        await client.perform(.retryRevocations)
        #expect(client.problem == nil && client.snapshot?.status.revocationPending == false)
        #expect(try TrustStore(restoring: rig.storage).allPeers().isEmpty)
    }

    @Test(arguments: [LocalStatus.Owner.service, .application])
    func keychainFailureKeepsLocalProtectionAndPreventsNetworking(owner: LocalStatus.Owner) throws {
        let rig = rig
        try rig.storage.saveData(Data([0]), for: "trusted-peers-v1")
        let state = AppState(defaults: rig.defaults, configFile: file, storage: rig.storage, owner: owner,
                             monitor: rig.monitor, assertions: rig.assertions, keeper: rig.keeper,
                             workDisplays: rig.workDisplays, performance: rig.performance,
                             sleep: rig.sleep, requestLock: { false })
        defer { state.shutdown(); removeDirectory() }
        state.bootstrap()
        state.setLANServerEnabled(true)
        state.generatePairingCode()
        #expect(state.remoteStorageUnavailable && state.listeningPort == nil && state.activePairingPayload == nil)
        #expect(!rig.held.isEmpty && state.isIdleAssertionActive)
        #expect(state.trustWarning != nil && state.localFingerprint == String(localized: "Unavailable"))
        #expect(state.localStatus().trustUnavailable == true)
        #expect(try rig.storage.loadData(for: "trusted-peers-v1") == Data([0]))
        #expect(try rig.storage.loadData(for: "local-device-identity-v1") == nil)
    }
}

@MainActor
private final class TestChannel: ServiceChannel {
    let session: ServiceSession
    var dropNextReply = false
    init(_ session: ServiceSession) { self.session = session }
    func send(_ data: Data, timeout: Duration) async throws -> Data {
        let reply = await session.handle(data)
        if dropNextReply {
            dropNextReply = false
            throw SessionTransportError.disconnected
        }
        return reply
    }
    func invalidate() {}
}


private final class ReadOnlyPeers: SecureKeyStorage, @unchecked Sendable {
    private let storage: InMemorySecureStorage
    private let lock = NSLock()
    private var writable = false
    init(storage: InMemorySecureStorage) { self.storage = storage }
    func allowWrites() { lock.withLock { writable = true } }
    func loadData(for key: String) throws -> Data? { try storage.loadData(for: key) }
    func saveData(_ data: Data, for key: String) throws {
        guard lock.withLock({ writable }) else { throw CocoaError(.fileWriteNoPermission) }
        try storage.saveData(data, for: key)
    }
    func deleteData(for key: String) throws { throw CocoaError(.fileWriteNoPermission) }
}
