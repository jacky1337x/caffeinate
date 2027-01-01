import Foundation
import Network
import XCTest
@testable import CaffeinateCore

final class LANIntegrationTests: XCTestCase {
    private actor MockMacState {
        var awakeMode: AwakeMode = .clamshellShield
        var strategy: ClamshellStrategy = .virtualDisplayOnLock
        var isLocked: Bool = false
        var lockCallCount: Int = 0
        let workID = UUID()
        var workRevision = UUID()
        var mounted = false
        var monitoring: MonitoringSummary?

        func share(_ summary: MonitoringSummary?) {
            monitoring = summary
        }
        let deviceId: UUID

        init(deviceId: UUID) {
            self.deviceId = deviceId
        }

        func snapshot() -> MacPowerSnapshot {
            MacPowerSnapshot(
                deviceId: deviceId,
                hostName: "Test-MBP",
                modelIdentifier: "TestMac1,1",
                osVersion: "27.3.1",
                awakeMode: awakeMode,
                clamshellStrategy: strategy,
                displayAssertionActive: awakeMode != .off,
                idleAssertionActive: awakeMode != .off,
                virtualDisplayActive: awakeMode == .clamshellShield && (strategy == .virtualDisplayAlways || isLocked),
                systemSleepDisabled: false,
                expiresAt: nil,
                isScreenLocked: isLocked,
                lockedSince: isLocked ? Date() : nil,
                idleSeconds: 12,
                isClamshellClosed: true,
                isOnACPower: true,
                batteryPercent: 100,
                isCharging: false,
                autoRevertOnBattery: true,
                displays: [
                    DisplayInfo(id: 3, name: "Test Display A", width: 3008, height: 1692, isBuiltin: false, isMain: true, isVirtual: false),
                    DisplayInfo(id: 5, name: "Test Display B", width: 1440, height: 2560, isBuiltin: false, isMain: false, isVirtual: false)
                ],
                recentEvents: [],
                displayDropoutCount: 0,
                connectedClientsCount: 1,
                pairedClientsCount: 1,
                workDisplays: [
                    WorkDisplayStatus(id: workID, name: "Portrait", width: 2160, height: 3840,
                                      refreshRate: 60, hiDPI: true, state: mounted ? .online : .saved,
                                      displayID: mounted ? 13 : nil, canMount: !mounted, canUnmount: mounted)
                ],
                workDisplayRevision: workRevision,
                monitoring: monitoring
            )
        }

        func handle(_ cmd: RemoteCommand) -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot) {
            switch cmd {
            case .getStatus:
                return (true, nil, snapshot())
            case .setAwake(let mode, _, let newStrategy):
                awakeMode = mode
                if let newStrategy { strategy = newStrategy }
                return (true, "已更新", snapshot())
            case .lockScreen:
                isLocked = true
                lockCallCount += 1
                return (true, "已锁屏", snapshot())
            case .setAutoRevertOnBattery:
                return (true, nil, snapshot())
            case .setWorkDisplay(let id, let target, let revision):
                guard id == workID, revision == workRevision, mounted != target else {
                    return (false, nil, snapshot())
                }
                mounted = target
                workRevision = UUID()
                return (true, nil, snapshot())
            case .ping:
                return (true, nil, snapshot())
            }
        }
    }

    private struct Loopback {
        let server: CaffeinateServer
        let client: CaffeinateClient
        let serverTrust: TrustStore
        let clientTrust: TrustStore
        let mockState: MockMacState
        let pairedMac: PairedPeer
        let endpoint: NWEndpoint
    }

    private func pairLoopback(
        deferReconnectMetadata: Bool = false,
        onStateChanged: @escaping @Sendable (ClientConnectionState) -> Void = { _ in },
        onRelayStateChanged: @escaping @Sendable (UUID, RelayState) -> Void = { _, _ in },
        onRelayRouteStateChanged: @escaping @Sendable (UUID, UUID, RelayState) -> Void = { _, _, _ in },
        hostedRelay: @escaping @Sendable (PairedPeer) async -> RelayConfiguration? = { _ in nil },
        acceptStatus: Bool = true,
        beforeLock: @escaping @Sendable () async -> Void = {},
        beforeLockReply: @escaping @Sendable () async -> Void = {}
    ) async throws -> Loopback {
        let serverTrust = TrustStore(storage: InMemorySecureStorage())
        let clientTrust = TrustStore(storage: InMemorySecureStorage())
        let mockState = MockMacState(deviceId: serverTrust.localIdentity().deviceId)

        let readyExp = expectation(description: "Server listening")
        let portBox = LockedBox<UInt16?>(nil)

        let server = CaffeinateServer(
            serverName: "Test-MBP",
            trustStore: serverTrust,
            port: nil,
            advertiseBonjour: false,
            snapshotProvider: { await mockState.snapshot() },
            commandHandler: { cmd, _ in
                if cmd == .getStatus && !acceptStatus { return (false, nil, await mockState.snapshot()) }
                if cmd == .lockScreen { await beforeLock() }
                if Task.isCancelled { return (false, nil, await mockState.snapshot()) }
                let result = await mockState.handle(cmd)
                if cmd == .lockScreen { await beforeLockReply() }
                return result
            },
            callbacks: CaffeinateServerCallbacks(
                onListeningPortChanged: { port in
                    if let port, portBox.value == nil {
                        portBox.value = port
                        readyExp.fulfill()
                    }
                },
                onRelayStateChanged: onRelayStateChanged,
                onRelayRouteStateChanged: onRelayRouteStateChanged,
                hostedRelay: hostedRelay
            )
        )

        try server.start(loopbackOnly: true)
        addTeardownBlock { server.stop() }
        await fulfillment(of: [readyExp], timeout: 5.0)
        let port = try XCTUnwrap(portBox.value)

        // Keep all test traffic on loopback, independent of the LAN address hint.
        let rawPayload = server.beginPairingSession(ttl: 60)
        let pairingPayload = PairingPayload(
            serverId: rawPayload.serverId,
            serverName: rawPayload.serverName,
            serverIdentityPublicKey: rawPayload.serverIdentityPublicKey,
            pairingSecret: rawPayload.pairingSecret,
            hostHint: "127.0.0.1",
            portHint: port,
            expiresAt: rawPayload.expiresAt
        )

        let snapshotExp = expectation(description: "Initial snapshot pushed")
        let receivedSnap = LockedBox<MacPowerSnapshot?>(nil)

        let client = CaffeinateClient(
            clientName: "Test-iPhone",
            trustStore: clientTrust,
            deferReconnectMetadata: deferReconnectMetadata,
            callbacks: CaffeinateClientCallbacks(
                onStateChanged: onStateChanged,
                onSnapshotReceived: { snap in
                    if receivedSnap.value == nil {
                        receivedSnap.value = snap
                        snapshotExp.fulfill()
                    }
                }
            )
        )

        let pairedMac = try await client.pair(using: pairingPayload)
        XCTAssertEqual(pairedMac.id, serverTrust.localIdentity().deviceId)
        await fulfillment(of: [snapshotExp], timeout: 5.0)
        XCTAssertEqual(receivedSnap.value?.awakeMode, .clamshellShield)

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)))
        return Loopback(server: server, client: client, serverTrust: serverTrust, clientTrust: clientTrust, mockState: mockState,
                        pairedMac: pairedMac, endpoint: endpoint)
    }

    func testConcurrentReconnectsCommitOnlyTheSelectedAddressAfterStatus() async throws {
        let pair = try await pairLoopback(deferReconnectMetadata: true, hostedRelay: { _ in
            XCTFail("A candidate cannot request enrollment")
            return nil
        })
        let store = pair.clientTrust
        let id = pair.pairedMac.id
        XCTAssertEqual(store.peer(id: id), pair.pairedMac, "Initial pairing must persist immediately")
        pair.client.disconnect()
        store.markPeerSeen(id: id, name: "Old name", host: "old.invalid", port: 1234)
        let original = try XCTUnwrap(store.peer(id: id))
        let endpoint = pair.endpoint
        let local = CaffeinateClient(clientName: "Local", trustStore: store, deferReconnectMetadata: true)
        let other = CaffeinateClient(clientName: "Other", trustStore: store, deferReconnectMetadata: true)
        defer { local.disconnect(); other.disconnect() }
        async let direct = local.connect(to: original, endpoint: endpoint)
        async let backup = other.connect(to: original, endpoint: endpoint, rememberEndpoint: false)
        _ = try await (direct, backup)
        XCTAssertThrowsError(try local.acceptReconnect())
        do {
            _ = try await other.sendCommand(.lockScreen)
            XCTFail("A candidate cannot issue control commands")
        } catch CaffeinateClientError.notConnected {}
        let count = await pair.mockState.lockCallCount
        XCTAssertEqual(count, 0)
        _ = try await local.sendCommand(.getStatus)
        _ = try await other.sendCommand(.getStatus)
        let enrollment = try await other.requestHostedRelay()
        XCTAssertNil(enrollment)
        XCTAssertEqual(store.peer(id: id), original)

        try local.acceptReconnect()
        let winner = try XCTUnwrap(store.peer(id: id))
        XCTAssertEqual(winner.name, pair.pairedMac.name)
        XCTAssertEqual(winner.pairedAt, original.pairedAt)
        XCTAssertEqual(winner.lastHost, "127.0.0.1")
        XCTAssertEqual(winner.lastPort, pair.pairedMac.lastPort)
        other.disconnect()
        XCTAssertThrowsError(try other.acceptReconnect())
        try local.acceptReconnect()
        XCTAssertEqual(store.peer(id: id), winner)
        let result = try await local.sendCommand(.setAutoRevertOnBattery(true))
        XCTAssertTrue(result.ok)
    }

    func testClosedCandidateKeepsItsFailureUntilTheNextOpen() async throws {
        let pair = try await pairLoopback()
        pair.client.disconnect()
        let client = CaffeinateClient(clientName: "Candidate", trustStore: pair.clientTrust,
                                      deferReconnectMetadata: true)
        defer { client.disconnect() }
        let peer = pair.pairedMac
        for afterStatus in [false, true] {
            _ = try await client.connect(to: peer, endpoint: pair.endpoint)
            if afterStatus { _ = try await client.sendCommand(.getStatus) }
            // Teardown is queued before the next request or promotion.
            client.disconnect()
            do {
                _ = try await client.sendCommand(.getStatus)
                XCTFail("Closed candidate returned a status")
            } catch {
                XCTAssertTrue(CaffeinateClient.canTryNextRoute(after: error))
            }
            XCTAssertThrowsError(try client.acceptReconnect()) {
                XCTAssertTrue(CaffeinateClient.canTryNextRoute(after: $0))
            }
            XCTAssertEqual(pair.clientTrust.peer(id: peer.id), peer)
        }
        _ = try await client.connect(to: peer, endpoint: pair.endpoint)
        _ = try await client.sendCommand(.getStatus)
        try client.acceptReconnect()
    }

    func testReconnectMergesCurrentHintsAndRechecksThePinOnAcceptance() async throws {
        let pair = try await pairLoopback()
        pair.client.disconnect()
        let store = pair.clientTrust
        let peer = pair.pairedMac
        let client = CaffeinateClient(clientName: "Private", trustStore: store, deferReconnectMetadata: true)
        defer { client.disconnect() }
        func prepare() async throws {
            _ = try await client.connect(to: peer, endpoint: pair.endpoint, rememberEndpoint: false)
            _ = try await client.sendCommand(.getStatus)
        }
        try await prepare()
        store.markPeerSeen(id: peer.id, host: "new.invalid", port: 5678)
        try client.acceptReconnect()
        XCTAssertEqual(store.peer(id: peer.id)?.lastHost, "new.invalid")
        XCTAssertEqual(store.peer(id: peer.id)?.lastPort, 5678)

        try await prepare()
        store.removePeer(id: peer.id)
        XCTAssertThrowsError(try client.acceptReconnect()) {
            XCTAssertEqual($0 as? CaffeinateCryptoError, .unauthorizedPeer)
        }
        XCTAssertThrowsError(try client.acceptReconnect()) {
            XCTAssertFalse(CaffeinateClient.canTryNextRoute(after: $0))
        }
        XCTAssertNil(store.peer(id: peer.id))
        store.upsertPeer(peer)
        try await prepare()
        let replacement = PairedPeer(id: peer.id, name: "Replacement", identityPublicKey: DeviceIdentity().publicKeyData)
        store.upsertPeer(replacement)
        XCTAssertThrowsError(try client.acceptReconnect()) {
            XCTAssertEqual($0 as? CaffeinateCryptoError, .identityKeyMismatch)
        }
        XCTAssertEqual(store.peer(id: peer.id), replacement)
    }

    func testFailedStatusCannotCommitFromClientQueueOrCaller() async throws {
        let pair = try await pairLoopback(acceptStatus: false)
        pair.client.disconnect()
        let holder = LockedBox<CaffeinateClient?>(nil)
        let checked = LockedBox(false)
        let client = CaffeinateClient(clientName: "Candidate", trustStore: pair.clientTrust, deferReconnectMetadata: true,
            callbacks: .init(onStateChanged: { state in
                guard case .connected = state, let candidate = holder.value else { return }
                do {
                    try candidate.acceptReconnect()
                    XCTFail("Handshake alone must not accept a candidate")
                } catch { checked.value = true }
            }))
        holder.value = client
        defer { holder.value = nil; client.disconnect() }
        _ = try await client.connect(to: pair.pairedMac, endpoint: pair.endpoint)
        XCTAssertTrue(checked.value)
        let result = try await client.sendCommand(.getStatus)
        XCTAssertFalse(result.ok)
        XCTAssertThrowsError(try client.acceptReconnect())
        XCTAssertEqual(pair.clientTrust.peer(id: pair.pairedMac.id), pair.pairedMac)
    }

    func testCancellationBeforeAndDuringOpenDoesNotReconnectOrStealTheNextLink() async throws {
        let pair = try await pairLoopback()
        pair.client.disconnect()
        let peer = pair.pairedMac
        let endpoint = pair.endpoint
        let opening = LockedBox<Task<PairedPeer, any Error>?>(nil)
        let starts = LockedBox(0)
        let client = CaffeinateClient(clientName: "Candidate", trustStore: pair.clientTrust, deferReconnectMetadata: true,
            callbacks: .init(onStateChanged: { state in
                if state == .connecting {
                    starts.value += 1
                    opening.value?.cancel()
                }
            }))
        defer { opening.value = nil; client.disconnect() }
        for alreadyCancelled in [true, false] {
            let (gate, start) = AsyncStream<Void>.makeStream()
            let attempt = Task {
                for await _ in gate {}
                return try await client.connect(to: peer, endpoint: endpoint)
            }
            opening.value = attempt
            if alreadyCancelled {
                client.disconnect()
                attempt.cancel()
            }
            start.finish()
            do {
                _ = try await attempt.value
                XCTFail("A cancelled connection unexpectedly succeeded")
            } catch is CancellationError {}
            XCTAssertEqual(starts.value, alreadyCancelled ? 0 : 1)
            XCTAssertEqual(pair.clientTrust.peer(id: peer.id), peer)
        }
        opening.value = nil
        _ = try await client.connect(to: peer, endpoint: endpoint)
        _ = try await client.sendCommand(.getStatus)
        try client.acceptReconnect()
    }

    func testHostedRelayNegotiationIsCompatibleWithLegacyStatusReplies() async throws {
        // Freeze the old associated-value layout independently of WireMessage.
        enum LegacyMessage: Codable {
            case commandResult(requestId: UUID, ok: Bool, message: String?, snapshot: MacPowerSnapshot)
        }
        let snapshot = await MockMacState(deviceId: UUID()).snapshot()
        let id = UUID()
        let encoder = WireFraming.makeJSONEncoder()
        let decoder = WireFraming.makeJSONDecoder()
        let old = LegacyMessage.commandResult(requestId: id, ok: true, message: nil, snapshot: snapshot)
        let advertised = WireMessage.commandResult(requestId: id, ok: true, message: nil,
                                                    snapshot: snapshot, hostedRelayVersion: 1)
        guard case .commandResult(let oldID, true, nil, let oldSnapshot) =
            try decoder.decode(LegacyMessage.self, from: encoder.encode(advertised)),
            case .commandResult(let newID, true, nil, let newSnapshot, nil) =
            try decoder.decode(WireMessage.self, from: encoder.encode(old)) else {
            return XCTFail("Legacy and current status replies must interoperate")
        }
        XCTAssertEqual(oldID, id)
        XCTAssertEqual(newID, id)
        XCTAssertEqual(oldSnapshot.deviceId, snapshot.deviceId)
        XCTAssertEqual(newSnapshot.deviceId, snapshot.deviceId)
    }

    func testHostedRelayRequiresAnExplicitRequestAfterDirectStatusOnEachConnection() async throws {
        let requested = LockedBox<PairedPeer?>(nil)
        let configuration = RelayConfiguration.automaticHosted()
        let pair = try await pairLoopback(hostedRelay: { peer in
            requested.value = peer
            return configuration
        })
        defer { pair.client.disconnect() }
        for reconnect in [false, true] {
            if reconnect {
                pair.client.disconnect()
                _ = try await pair.client.connect(to: pair.pairedMac, endpoint: pair.endpoint)
                requested.value = nil
            }
            // Neither the initial pushed snapshot nor another successful
            // command should authorize the new message on this connection.
            _ = try await pair.client.sendCommand(.setAutoRevertOnBattery(true))
            let early = try await pair.client.requestHostedRelay()
            XCTAssertNil(early)
            let result = try await pair.client.sendCommand(.getStatus)
            XCTAssertTrue(result.ok)
            XCTAssertNil(requested.value)
            let imported = try await pair.client.requestHostedRelay()
            XCTAssertTrue(imported == configuration)
            XCTAssertEqual(requested.value?.id, pair.client.identity.deviceId)
            XCTAssertTrue(requested.value?.identityPublicKey == pair.client.identity.publicKeyData)
        }
    }

    func testHostedRelayNotNegotiatedOnFailedStatus() async throws {
        let pair = try await pairLoopback(hostedRelay: { _ in
            XCTFail("An unsuccessful status response cannot negotiate enrollment")
            return nil
        }, acceptStatus: false)
        defer { pair.client.disconnect() }
        let failed = try await pair.client.sendCommand(.getStatus)
        XCTAssertFalse(failed.ok)
        let configuration = try await pair.client.requestHostedRelay()
        XCTAssertNil(configuration)
    }

    func testHostedRelayConfigurationsStayWithTheRequestingPhone() async throws {
        let routes = LockedBox<[UUID: RelayConfiguration]>([:])
        let pair = try await pairLoopback(hostedRelay: { peer in routes.value[peer.id] })
        let other = CaffeinateClient(clientName: "Test-iPhone", trustStore: TrustStore(storage: InMemorySecureStorage()))
        defer { pair.client.disconnect(); other.disconnect() }
        let payload = pair.server.beginPairingSession(ttl: 60)
        _ = try await other.pair(using: payload, endpoint: pair.endpoint)
        let first = RelayConfiguration.automaticHosted()
        let second = RelayConfiguration.automaticHosted()
        routes.value = [pair.client.identity.deviceId: first, other.identity.deviceId: second]
        _ = try await pair.client.sendCommand(.getStatus)
        _ = try await other.sendCommand(.getStatus)
        async let firstReply = pair.client.requestHostedRelay()
        async let secondReply = other.requestHostedRelay()
        let received = try await (firstReply, secondReply)
        XCTAssertTrue(received.0 == first && received.1 == second)
    }

    func testHostedRelayDeclinesNilManualAndCustomRoutesWithoutDroppingDirectControl() async throws {
        let offered = LockedBox<RelayConfiguration?>(nil)
        let pair = try await pairLoopback(hostedRelay: { _ in offered.value })
        defer { pair.client.disconnect() }
        _ = try await pair.client.sendCommand(.getStatus)
        let unavailable = try await pair.client.requestHostedRelay()
        XCTAssertNil(unavailable)
        for endpoint in [RelayConfiguration.hostedEndpoint, "wss://example.test/v1/relay"] {
            offered.value = try RelayConfiguration(endpoint: endpoint, token: UUID().uuidString,
                                                   secret: RelayConfiguration.generateSecret())
            let rejected = try await pair.client.requestHostedRelay()
            XCTAssertNil(rejected)
        }
        let reply = try await pair.client.sendCommand(.getStatus)
        XCTAssertTrue(reply.ok)
    }

    func testHostedRelayDiscardsPendingReplyAfterRevocationOnEitherDevice() async throws {
        for revokeOnMac in [false, true] {
            let started = expectation(description: "Enrollment requested")
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let pair = try await pairLoopback(hostedRelay: { _ in
                started.fulfill()
                for await _ in gate {}
                return .automaticHosted()
            })
            defer { pair.client.disconnect() }
            _ = try await pair.client.sendCommand(.getStatus)
            let pending = Task { try await pair.client.requestHostedRelay() }
            await fulfillment(of: [started], timeout: 5)
            if revokeOnMac { pair.server.revokePeer(id: pair.client.identity.deviceId) }
            else { pair.clientTrust.removePeer(id: pair.pairedMac.id) }
            release.finish()
            do {
                _ = try await pending.value
                XCTFail("A revoked pairing must not receive a configuration")
            } catch CaffeinateCryptoError.unauthorizedPeer {
                XCTAssertFalse(revokeOnMac)
            } catch CaffeinateClientError.connectionClosed, NWError.posix(.ECONNRESET) {
                XCTAssertTrue(revokeOnMac)
            }
        }
    }

    func testLoopbackE2EEPairingCommandsAndReconnect() async throws {
        let loopback = try await pairLoopback()
        let client = loopback.client
        let mockState = loopback.mockState

        let lockResult = try await client.sendCommand(.lockScreen)
        XCTAssertTrue(lockResult.ok)
        XCTAssertTrue(lockResult.snapshot.isScreenLocked)
        XCTAssertTrue(lockResult.snapshot.virtualDisplayActive)
        let lockCount = await mockState.lockCallCount
        XCTAssertEqual(lockCount, 1)

        let modeResult = try await client.sendCommand(.setAwake(mode: .standard, duration: .minutes(60), strategy: nil))
        XCTAssertTrue(modeResult.ok)
        XCTAssertEqual(modeResult.snapshot.awakeMode, .standard)

        // Reconnect immediately, while callbacks from the cancelled socket may still arrive.
        client.disconnect()
        let reconnected = try await client.connect(to: loopback.pairedMac, endpoint: loopback.endpoint)
        XCTAssertEqual(reconnected.id, loopback.pairedMac.id)

        let statusResult = try await client.sendCommand(.getStatus)
        XCTAssertEqual(statusResult.snapshot.awakeMode, .standard)
        XCTAssertTrue(statusResult.snapshot.isScreenLocked)
        let lockCountAfterReconnect = await mockState.lockCallCount
        XCTAssertEqual(lockCountAfterReconnect, 1)
        client.disconnect()
    }

    func testDisconnectAfterLockBeforeReplyDoesNotReplayCommand() async throws {
        let locked = expectation(description: "Mac handled the lock request")
        let (gate, reply) = AsyncStream<Void>.makeStream()
        defer { reply.finish() }
        let loopback = try await pairLoopback(beforeLockReply: {
            locked.fulfill()
            for await _ in gate {}
        })
        let client = loopback.client
        let pending = Task { try await client.sendCommand(.lockScreen) }
        await fulfillment(of: [locked], timeout: 5)
        client.disconnect()
        _ = try await client.connect(to: loopback.pairedMac, endpoint: loopback.endpoint)
        reply.finish()
        do {
            _ = try await pending.value
            XCTFail("An interrupted command must not return success on the next connection")
        } catch CaffeinateClientError.connectionClosed {
            // Only a fresh status on the new connection can tell us the result.
        }
        let status = try await client.sendCommand(.getStatus)
        XCTAssertTrue(status.snapshot.isScreenLocked)
        let lockCount = await loopback.mockState.lockCallCount
        XCTAssertEqual(lockCount, 1)
        client.disconnect()
    }

    func testWorkDisplayRoundTripRejectsStaleRevisionAndPreservesShield() async throws {
        let client = try await pairLoopback().client
        defer { client.disconnect() }
        let initial = try await client.sendCommand(.getStatus).snapshot
        let display = try XCTUnwrap(initial.workDisplays?.first)
        let revision = try XCTUnwrap(initial.workDisplayRevision)
        XCTAssertTrue(display.canMount)
        XCTAssertNil(display.displayID)
        let mount = try await client.sendCommand(.setWorkDisplay(id: display.id, mounted: true, revision: revision))
        XCTAssertTrue(mount.ok)
        XCTAssertEqual(mount.snapshot.workDisplays?.first?.displayID, 13)
        XCTAssertEqual(mount.snapshot.virtualDisplayActive, initial.virtualDisplayActive)
        let next = try XCTUnwrap(mount.snapshot.workDisplayRevision)
        XCTAssertNotEqual(next, revision)
        let stale = try await client.sendCommand(.setWorkDisplay(id: display.id, mounted: false, revision: revision))
        XCTAssertFalse(stale.ok)
        XCTAssertEqual(stale.snapshot.workDisplays?.first?.state, .online)
        let unmount = try await client.sendCommand(.setWorkDisplay(id: display.id, mounted: false, revision: next))
        XCTAssertTrue(unmount.ok)
        XCTAssertEqual(unmount.snapshot.workDisplays, initial.workDisplays)
        XCTAssertEqual(unmount.snapshot.awakeMode, initial.awakeMode)
    }

    func testWorkDisplaySnapshotCompatibility() async throws {
        struct LegacyReader: Decodable {
            let deviceId: UUID
            let virtualDisplayActive: Bool
            let displays: [DisplayInfo]
        }
        let sample = await MockMacState(deviceId: UUID()).snapshot()
        let data = try WireFraming.makeJSONEncoder().encode(sample)
        let decoder = WireFraming.makeJSONDecoder()
        let old = try decoder.decode(LegacyReader.self, from: data)
        XCTAssertEqual(old.deviceId, sample.deviceId)
        XCTAssertEqual(old.virtualDisplayActive, sample.virtualDisplayActive)
        XCTAssertEqual(old.displays, sample.displays)

        var values = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        values.removeValue(forKey: "workDisplayRevision")
        values.removeValue(forKey: "workDisplays")
        let legacy = try JSONSerialization.data(withJSONObject: values)
        let decoded = try decoder.decode(MacPowerSnapshot.self, from: legacy)
        XCTAssertNil(decoded.workDisplayRevision)
        XCTAssertNil(decoded.workDisplays)
        XCTAssertEqual(decoded.displays, sample.displays)
    }

    func testMonitoringSummaryIsOptInAndRoundTripsWithoutTaskDetails() async throws {
        let pair = try await pairLoopback()
        defer { pair.client.disconnect() }
        let initial = try await pair.client.sendCommand(.getStatus).snapshot
        XCTAssertNil(initial.monitoring)

        let summary = MonitoringSummary(
            sampledAt: Date(timeIntervalSince1970: 1_800_000_000), cpuPercent: 33.5, usedMemoryBytes: 4_000_000_000,
            totalMemoryBytes: 8_000_000_000, receivedBytesPerSecond: 120.5, sentBytesPerSecond: 0,
            runningTasks: 3, waitingTasks: 1, failedTasks: 0, staleTasks: 2,
            activeAlerts: ["taskWaiting", "taskStale", "futureAlert"], displayInterruptions: 1, disconnectedDisplays: 2
        )
        await pair.mockState.share(summary)
        let shared = try await pair.client.sendCommand(.getStatus).snapshot
        XCTAssertEqual(shared.monitoring, summary)
        let encoded = try WireFraming.makeJSONEncoder().encode(shared)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let aggregates = try XCTUnwrap(fields["monitoring"] as? [String: Any])
        XCTAssertEqual(Set(aggregates.keys), [
            "sampledAt", "cpuPercent", "usedMemoryBytes", "totalMemoryBytes", "receivedBytesPerSecond",
            "sentBytesPerSecond", "runningTasks", "waitingTasks", "failedTasks", "staleTasks", "activeAlerts",
            "displayInterruptions", "disconnectedDisplays"
        ])
        XCTAssertEqual(aggregates["activeAlerts"] as? [String], summary.activeAlerts)
        XCTAssertEqual(aggregates["sampledAt"] as? Int, 1_800_000_000_000)
        struct EarlierReader: Decodable {
            let deviceId: UUID
            let workDisplays: [WorkDisplayStatus]?
        }
        let earlier = try WireFraming.makeJSONDecoder().decode(EarlierReader.self, from: encoded)
        XCTAssertEqual(earlier.deviceId, initial.deviceId)
        XCTAssertEqual(earlier.workDisplays, initial.workDisplays)

        await pair.mockState.share(nil)
        let unshared = try await pair.client.sendCommand(.getStatus).snapshot
        XCTAssertNil(unshared.monitoring)
        let bytes = try WireFraming.makeJSONEncoder().encode(unshared)
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertNil(legacy["monitoring"])
        XCTAssertNil(try WireFraming.makeJSONDecoder().decode(MacPowerSnapshot.self, from: bytes).monitoring)
    }

    func testMonitoringPreservesUnknownsSeparatelyFromZero() throws {
        let partial = MonitoringSummary(
            sampledAt: Date(timeIntervalSince1970: 1_800_000_000), cpuPercent: 0, usedMemoryBytes: nil,
            totalMemoryBytes: nil, receivedBytesPerSecond: nil, sentBytesPerSecond: nil, runningTasks: nil,
            waitingTasks: nil, failedTasks: nil, staleTasks: nil, activeAlerts: [], displayInterruptions: 0,
            disconnectedDisplays: nil
        )
        let data = try WireFraming.makeJSONEncoder().encode(partial)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["sampledAt", "cpuPercent", "activeAlerts", "displayInterruptions"])
        XCTAssertEqual(try WireFraming.makeJSONDecoder().decode(MonitoringSummary.self, from: data), partial)
    }

    func testRevokingPairedDeviceDisconnectsLiveSession() async throws {
        let closed = expectation(description: "The paired phone observed the disconnect")
        let loopback = try await pairLoopback(onStateChanged: { state in
            switch state {
            case .failed, .disconnected: closed.fulfill()
            default: break
            }
        })
        let id = loopback.client.identity.deviceId
        XCTAssertEqual(loopback.server.connectedPeers.map(\.id), [id])
        XCTAssertNotNil(loopback.serverTrust.peer(id: id))
        loopback.server.revokePeer(id: id)
        XCTAssertNil(loopback.serverTrust.peer(id: id))
        XCTAssertTrue(loopback.server.connectedPeers.isEmpty)
        await fulfillment(of: [closed], timeout: 5)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

#if os(macOS)
extension LANIntegrationTests {
    private func launchRelay(token: String, port: UInt16 = 0) async throws -> (RelayFixture, UInt16) {
        guard let executable = ProcessInfo.processInfo.environment["CAFFEINATE_TEST_RELAY"] else {
            throw XCTSkip("Set CAFFEINATE_TEST_RELAY to a local relay test executable")
        }
        let process = try RelayFixture(executable: executable, arguments: ["-listen", "127.0.0.1:\(port)"], token: token)
        addTeardownBlock { try await process.stop() }
        return (process, try await process.ready(port: port))
    }

    func testContactWatchLifecycleWithoutRelayingDeviceData() async throws {
        guard ProcessInfo.processInfo.environment["CAFFEINATE_TEST_WATCH"] == "1" else {
            throw XCTSkip("Run make test-cloudflare to include the alert service")
        }
        let token = UUID().uuidString
        let (_, port) = try await launchRelay(token: token)
        func watch() throws -> ContactWatch {
            ContactWatch(try RelayConfiguration(loopbackPort: port, token: token, secret: RelayConfiguration.generateSecret()))
        }
        let phone = try watch()
        let id = String(repeating: "a", count: 32)
        let nextID = String(repeating: "b", count: 32)
        let device = String(repeating: "ab", count: 32)
        let initial = try await phone.inspect()
        XCTAssertNil(initial)
        let inactive = try await phone.beat(id: id)
        XCTAssertFalse(inactive)
        try await phone.subscribe(id: id, deviceToken: device)
        let waiting = try await phone.inspect()
        XCTAssertEqual(waiting, ContactSubscription(id: id, active: false))
        let otherPhone = try await watch().inspect()
        XCTAssertNil(otherPhone)
        let active = try await phone.beat(id: id)
        XCTAssertTrue(active)
        let refreshed = try await phone.refresh(id: id, deviceToken: device + "aa")
        XCTAssertTrue(refreshed)
        let current = try await phone.inspect()
        XCTAssertEqual(current, ContactSubscription(id: id, active: true))
        try await phone.subscribe(id: nextID, deviceToken: device)
        try await phone.cancel(id: id)
        let stale = try await phone.beat(id: id)
        XCTAssertFalse(stale)
        let replaced = try await phone.inspect()
        XCTAssertEqual(replaced, ContactSubscription(id: nextID, active: false))
        try await phone.cancel(id: nextID)
        let final = try await phone.refresh(id: nextID, deviceToken: device)
        XCTAssertFalse(final)
        let removed = try await phone.inspect()
        XCTAssertNil(removed)
    }

    /// Use the actual enrollment exchange before disabling TCP, with a local
    /// Worker in CI or an explicit opt-in against production. No operator token.
    func testAutomaticHostedRelayAfterOfflinePairing() async throws {
        let online = ProcessInfo.processInfo.environment["CAFFEINATE_TEST_PUBLIC_ISSUE"] == "1"
        guard online || ProcessInfo.processInfo.environment["CAFFEINATE_TEST_WATCH"] == "1" else {
            throw XCTSkip("Run make test-worker-interop to include automatic enrollment")
        }
        let created = RelayConfiguration.automaticHosted()
        let registered = expectation(description: "Automatic route registered")
        registered.assertForOverFulfill = false
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in
            if state == .waiting { registered.fulfill() }
        }, hostedRelay: { _ in created })
        _ = try await pair.client.sendCommand(.getStatus)
        let result = try await pair.client.requestHostedRelay()
        let received = try XCTUnwrap(result)
        XCTAssertEqual(received, created)
        let phone = pair.client.identity.deviceId
        pair.client.disconnect()
        pair.server.stopListening()
        let host: RelayConfiguration, join: RelayConfiguration
        if online {
            host = created
            join = received
        } else {
            let (_, port) = try await launchRelay(token: UUID().uuidString)
            host = try created.onTestRelay(port: port)
            join = try received.onTestRelay(port: port)
        }
        try pair.server.configureRelay(host, for: phone)
        defer { try? pair.server.configureRelay(nil, for: phone) }
        await fulfillment(of: [registered], timeout: 20)
        // Ensure the phone must obtain its own bearer even in this single-process test.
        let ticket = try await HostedRelayAdmission.shared.bearer(for: host)
        await HostedRelayAdmission.shared.invalidate(host, bearer: ticket)
        let client = CaffeinateClient(clientName: "Automatic smoke test", trustStore: pair.clientTrust)
        defer { client.disconnect() }
        let connected = try await client.connect(to: pair.pairedMac, relay: join)
        let status = try await client.sendCommand(.getStatus)
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.snapshot.deviceId, connected.id)
        XCTAssertEqual(connected.id, pair.pairedMac.id)
        XCTAssertNil(pair.server.currentPort)
        let watch = ContactWatch(join)
        let absent = try await watch.inspect()
        XCTAssertNil(absent)
        if !online {
            let id = String(repeating: "b", count: 32)
            try await watch.subscribe(id: id, deviceToken: String(repeating: "ab", count: 32))
            let active = try await ContactWatch(host).beat(id: id)
            XCTAssertTrue(active)
            try await watch.cancel(id: id)
        }
    }

    /// Opt-in online smoke test. Both devices, all telemetry and the route
    /// are ephemeral. A normal test run never contacts the public endpoint.
    func testHostedRelayStatusAfterDirectPairing() async throws {
        guard let path = ProcessInfo.processInfo.environment["CAFFEINATE_HOSTED_TEST_FILE"] else {
            throw XCTSkip("Set CAFFEINATE_HOSTED_TEST_FILE to test the deployed relay")
        }
        let credentials = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let config = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint,
            token: try XCTUnwrap(credentials["CAFFEINATE_RELAY_TOKEN"]), secret: RelayConfiguration.generateSecret())
        let registered = expectation(description: "Hosted Mac registered")
        registered.assertForOverFulfill = false
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in
            if state == .waiting { registered.fulfill() }
        })
        let phone = pair.client.identity
        let code = try config.hostedSetupCode(mac: pair.serverTrust.localIdentity(),
                                               phone: XCTUnwrap(pair.serverTrust.peer(id: phone.deviceId)))
        let imported = try RelayConfiguration.fromHostedSetupCode(code, mac: pair.pairedMac, phone: phone)
        pair.client.disconnect()
        pair.server.stopListening()
        try pair.server.configureRelay(config, for: phone.deviceId)
        defer { try? pair.server.configureRelay(nil, for: phone.deviceId) }
        await fulfillment(of: [registered], timeout: 20)
        let client = CaffeinateClient(clientName: "Hosted smoke test", trustStore: pair.clientTrust)
        defer { client.disconnect() }
        let mac = try await client.connect(to: pair.pairedMac, relay: imported)
        let status = try await client.sendCommand(.getStatus)
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.snapshot.deviceId, mac.id)
        XCTAssertEqual(mac.id, pair.pairedMac.id)
        XCTAssertNil(pair.server.currentPort)
    }

    func testSelfHostedRelayParallelRoutesForOnePhone() async throws {
        let tokenA = UUID().uuidString, tokenB = UUID().uuidString
        let (_, portA) = try await launchRelay(token: tokenA)
        let (_, portB) = try await launchRelay(token: tokenB)
        var a = RelayRoute(configuration: try RelayConfiguration(loopbackPort: portA, token: tokenA,
                                                                 secret: RelayConfiguration.generateSecret()))
        let b = RelayRoute(configuration: try RelayConfiguration(loopbackPort: portB, token: tokenB,
                                                                secret: RelayConfiguration.generateSecret()))
        let events = LockedBox<[UUID: [RelayState]]>([:])
        let peerIDs = LockedBox<Set<UUID>>([])
        let aggregate = LockedBox<RelayState>(.disabled)
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in aggregate.value = state },
            onRelayRouteStateChanged: { peerID, routeID, state in
                peerIDs.value.insert(peerID)
                events.value[routeID, default: []].append(state)
            }, hostedRelay: { _ in
                XCTFail("A relay connection must not enroll another route")
                return nil
            })
        let id = pair.client.identity.deviceId
        pair.client.disconnect()
        pair.server.stopListening()
        let first = CaffeinateClient(clientName: "Route A", trustStore: pair.clientTrust)
        let second = CaffeinateClient(clientName: "Route B", trustStore: pair.clientTrust)
        defer { first.disconnect(); second.disconnect() }

        func awaitState(_ route: UUID, _ state: RelayState, count: Int = 1) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while (events.value[route] ?? []).filter({ $0 == state }).count < count {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Expected \(state) × \(count), saw \(events.value[route] ?? [])")
                    throw RelayError.unavailable
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        try pair.server.configureRelays([a, b], for: id)
        try await awaitState(a.id, .waiting)
        try await awaitState(b.id, .waiting)
        _ = try await first.connect(to: pair.pairedMac, relay: a.configuration)
        _ = try await second.connect(to: pair.pairedMac, relay: b.configuration)
        try await awaitState(a.id, .connected)
        try await awaitState(b.id, .connected)
        XCTAssertEqual(pair.server.connectedPeers.map(\.id), [id])
        let before = events.value
        try pair.server.configureRelays([b, a], for: id)
        let duplicateID = RelayRoute(id: b.id, configuration: a.configuration)
        let duplicateURL = RelayRoute(configuration: b.configuration, enabled: false)
        XCTAssertThrowsError(try pair.server.configureRelays([b, duplicateID], for: id))
        XCTAssertThrowsError(try pair.server.configureRelays([b, duplicateURL], for: id))
        XCTAssertEqual(events.value, before)

        a.enabled = false
        try pair.server.configureRelays([a, b], for: id)
        XCTAssertEqual(events.value[a.id]?.last, .disabled)
        XCTAssertThrowsError(try pair.server.retryRelay(a.id, for: id))
        do {
            _ = try await first.sendCommand(.getStatus)
            XCTFail("Disabled route still connected")
        } catch RelayError.unavailable, CaffeinateClientError.notConnected, CaffeinateClientError.connectionClosed {}
        let status = try await second.sendCommand(.getStatus)
        XCTAssertEqual(status.snapshot.deviceId, pair.pairedMac.id)
        let throughRelay = try await second.requestHostedRelay()
        XCTAssertNil(throughRelay)

        a.enabled = true
        a.configuration = try RelayConfiguration(loopbackPort: portA, token: tokenB, secret: RelayConfiguration.generateSecret())
        try pair.server.configureRelays([a, b], for: id)
        try await awaitState(a.id, .failed(.rejected))
        try pair.server.retryRelay(a.id, for: id)
        try await awaitState(a.id, .failed(.rejected), count: 2)
        XCTAssertEqual(aggregate.value, .connected)
        a.configuration = try RelayConfiguration(loopbackPort: portA, token: tokenA, secret: RelayConfiguration.generateSecret())
        try pair.server.configureRelays([a, b], for: id)
        try await awaitState(a.id, .waiting, count: 2)
        _ = try await first.connect(to: pair.pairedMac, relay: a.configuration)
        let changed = try await first.sendCommand(.setAwake(mode: .standard, duration: nil, strategy: nil))
        XCTAssertTrue(changed.ok)
        let observed = try await second.sendCommand(.getStatus)
        XCTAssertEqual(observed.snapshot.awakeMode, .standard)
        XCTAssertEqual(events.value[b.id], before[b.id], "Route B must keep its original authenticated session")
        XCTAssertEqual(peerIDs.value, [id])

        pair.server.revokePeer(id: id)
        XCTAssertNil(pair.serverTrust.peer(id: id))
        XCTAssertEqual(aggregate.value, .disabled)
        XCTAssertTrue(pair.server.connectedPeers.isEmpty)
        XCTAssertThrowsError(try pair.server.configureRelays([a, b], for: id))
        for route in [a, b] {
            XCTAssertEqual(events.value[route.id]?.last, .disabled)
            XCTAssertThrowsError(try pair.server.retryRelay(route.id, for: id))
        }
    }

    func testSelfHostedRelayAndDirectFailover() async throws {
        let token = UUID().uuidString
        let (process, port) = try await launchRelay(token: token)
        let config = try RelayConfiguration(loopbackPort: port, token: token, secret: RelayConfiguration.generateSecret())
        let waiting = expectation(description: "Both relay routes registered")
        waiting.expectedFulfillmentCount = 2
        let locked = expectation(description: "Lock reached the authenticated Mac")
        let (gate, reply) = AsyncStream<Void>.makeStream()
        defer { reply.finish() }
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in
            if state == .waiting { waiting.fulfill() }
        }, beforeLockReply: {
            locked.fulfill()
            for await _ in gate {}
        })
        let peerID = pair.client.identity.deviceId
        pair.client.disconnect()
        let second = CaffeinateClient(clientName: "Other phone", trustStore: TrustStore(storage: InMemorySecureStorage()))
        defer { second.disconnect() }
        let payload = pair.server.beginPairingSession(ttl: 60)
        let otherMac = try await second.pair(using: payload, endpoint: pair.endpoint)
        second.disconnect()
        let otherConfig = try RelayConfiguration(loopbackPort: port, token: token, secret: RelayConfiguration.generateSecret())
        try pair.server.configureRelay(config, for: peerID)
        try pair.server.configureRelay(otherConfig, for: second.identity.deviceId)
        await fulfillment(of: [waiting], timeout: 10)

        let first = CaffeinateClient(clientName: "First phone", trustStore: pair.clientTrust)
        defer { first.disconnect() }
        let mac = try await first.connect(to: pair.pairedMac, relay: config)
        XCTAssertEqual(mac.id, pair.pairedMac.id)
        _ = try await second.connect(to: otherMac, relay: otherConfig)
        let status = try await first.sendCommand(.getStatus)
        XCTAssertEqual(status.snapshot.deviceId, mac.id)
        let pending = Task { try await first.sendCommand(.lockScreen) }
        await fulfillment(of: [locked], timeout: 5)
        try pair.server.configureRelay(nil, for: peerID)
        do {
            _ = try await pending.value
            XCTFail("Interrupted command unexpectedly succeeded")
        } catch RelayError.unavailable {
            // The next authenticated status request must establish its outcome.
        }
        reply.finish()
        let after = try await second.sendCommand(.getStatus)
        XCTAssertTrue(after.snapshot.isScreenLocked)
        pair.server.revokePeer(id: second.identity.deviceId)
        XCTAssertNil(pair.serverTrust.peer(id: second.identity.deviceId))
        XCTAssertFalse(pair.server.connectedPeers.contains { $0.id == second.identity.deviceId })
        XCTAssertThrowsError(try pair.server.configureRelay(otherConfig, for: second.identity.deviceId))
        do {
            _ = try await second.sendCommand(.lockScreen)
            XCTFail("Revoked phone could still send a command")
        } catch RelayError.unavailable, CaffeinateClientError.notConnected {
            // The connection may already have observed the close before send.
        }
        try await process.stop()
        _ = try await first.connect(to: mac, endpoint: pair.endpoint)
        let direct = try await first.sendCommand(.getStatus)
        XCTAssertTrue(direct.snapshot.isScreenLocked)
        let count = await pair.mockState.lockCallCount
        XCTAssertEqual(count, 1)
    }

    func testSelfHostedRelaySurvivesStoppingDirectListenerAndCancelsQueuedWork() async throws {
        let token = UUID().uuidString
        let (_, port) = try await launchRelay(token: token)
        let config = try RelayConfiguration(loopbackPort: port, token: token, secret: RelayConfiguration.generateSecret())
        let registered = expectation(description: "Mac registered")
        let queued = expectation(description: "Command waiting for Mac")
        let cancelled = expectation(description: "Queued work cancelled when route closed")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in
            if state == .waiting { registered.fulfill() }
        }, beforeLock: {
            queued.fulfill()
            for await _ in gate {}
            if Task.isCancelled { cancelled.fulfill() }
        })
        let id = pair.client.identity.deviceId
        try pair.server.configureRelay(config, for: id)
        await fulfillment(of: [registered], timeout: 5)
        let client = CaffeinateClient(clientName: "Same phone", trustStore: pair.clientTrust)
        defer { client.disconnect() }
        _ = try await client.connect(to: pair.pairedMac, relay: config)
        XCTAssertEqual(pair.server.connectedPeers.map(\.id), [id])
        pair.server.stopListening()
        XCTAssertNil(pair.server.currentPort)
        XCTAssertEqual(pair.server.connectedPeers.map(\.id), [id])
        let status = try await client.sendCommand(.getStatus)
        XCTAssertEqual(status.snapshot.deviceId, pair.pairedMac.id)
        let pending = Task { try await client.sendCommand(.lockScreen) }
        await fulfillment(of: [queued], timeout: 5)
        try pair.server.configureRelay(nil, for: id)
        await fulfillment(of: [cancelled], timeout: 5)
        do {
            _ = try await pending.value
            XCTFail("A queued command must not succeed on a disabled route")
        } catch RelayError.unavailable {}
        let count = await pair.mockState.lockCallCount
        XCTAssertEqual(count, 0)
        XCTAssertTrue(pair.server.connectedPeers.isEmpty)
    }

    func testSelfHostedRelayAdmissionAndRestart() async throws {
        let token = UUID().uuidString
        let (process, port) = try await launchRelay(token: token)
        let secret = RelayConfiguration.generateSecret()
        let config = try RelayConfiguration(loopbackPort: port, token: token, secret: secret)
        let wrong = try RelayConfiguration(loopbackPort: port, token: UUID().uuidString, secret: secret)
        let initial = expectation(description: "Initial registration")
        let restarted = expectation(description: "Mac re-registered after the relay restarted")
        let firstRegistration = LockedBox(true)
        let pair = try await pairLoopback(onRelayStateChanged: { _, state in
            guard state == .waiting else { return }
            if firstRegistration.value {
                firstRegistration.value = false
                initial.fulfill()
            } else {
                restarted.fulfill()
            }
        })
        let client = pair.client
        defer { client.disconnect() }
        client.disconnect()
        do {
            _ = try await client.connect(to: pair.pairedMac, relay: wrong)
            XCTFail("Invalid token admitted")
        } catch RelayError.rejected {}
        do {
            _ = try await client.connect(to: pair.pairedMac, relay: config)
            XCTFail("Reached an unregistered route")
        } catch RelayError.offline {}

        try pair.server.configureRelay(config, for: client.identity.deviceId)
        await fulfillment(of: [initial], timeout: 5)
        _ = try await client.connect(to: pair.pairedMac, relay: config)
        try await process.stop()
        _ = try await launchRelay(token: token, port: port)
        await fulfillment(of: [restarted], timeout: 10)
        let peer = try await client.connect(to: pair.pairedMac, relay: config)
        XCTAssertEqual(peer.id, pair.pairedMac.id)
        let fresh = try await client.sendCommand(.getStatus)
        XCTAssertEqual(fresh.snapshot.deviceId, peer.id)
        try pair.server.configureRelay(nil, for: client.identity.deviceId)
    }
}
#endif
