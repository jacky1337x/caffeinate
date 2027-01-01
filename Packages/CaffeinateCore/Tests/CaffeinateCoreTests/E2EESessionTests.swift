import CryptoKit
import Foundation
import XCTest
@testable import CaffeinateCore

final class E2EESessionTests: XCTestCase {
    func testBackgroundOwnerRestoresTrustWithoutReplacingUnreadableRecords() throws {
        let storage = InMemorySecureStorage()
        let primary = TrustStore(storage: storage)
        let identity = primary.localIdentity()
        let peer = PairedPeer(id: UUID(), name: "Phone", identityPublicKey: DeviceIdentity().publicKeyData)
        primary.upsertPeer(peer)
        let restored = try TrustStore(restoring: storage)
        XCTAssertEqual(restored.localIdentity().publicKeyData, identity.publicKeyData)
        XCTAssertEqual(restored.allPeers(), [peer])
        try storage.saveData(Data([1]), for: "local-device-identity-v1")
        XCTAssertThrowsError(try TrustStore(restoring: storage))
        XCTAssertEqual(try storage.loadData(for: "local-device-identity-v1"), Data([1]))
        try storage.deleteData(for: "local-device-identity-v1")
        XCTAssertThrowsError(try TrustStore(restoring: storage))
        try storage.saveData(JSONEncoder().encode([peer, peer]), for: "trusted-peers-v1")
        XCTAssertThrowsError(try TrustStore(restoring: storage))
        XCTAssertNil(try storage.loadData(for: "local-device-identity-v1"))
    }

    func testPairingPayloadURIRoundTrip() throws {
        let serverId = UUID()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let secret = SecureRandom.bytes(count: 32)
        let expiry = Date(timeIntervalSince1970: floor(Date().addingTimeInterval(300).timeIntervalSince1970))

        let payload = PairingPayload(
            serverId: serverId,
            serverName: "Test Mac",
            serverIdentityPublicKey: key,
            pairingSecret: secret,
            hostHint: "192.0.2.42",
            portHint: 54321,
            expiresAt: expiry
        )

        let uri = try payload.toURIString()
        XCTAssertTrue(uri.hasPrefix("caffeinate://pair?v=1&p="))

        let parsed = try PairingPayload.parse(from: uri)
        XCTAssertEqual(parsed, payload)
        XCTAssertEqual(parsed.fingerprint, KeyFingerprint.format(publicKeyData: key))
    }

    func testFullPairingHandshakeAndEncryptedRoundTrip() throws {
        let serverStore = TrustStore(storage: InMemorySecureStorage())
        let clientStore = TrustStore(storage: InMemorySecureStorage())
        let serverId = serverStore.localIdentity()
        let clientId = clientStore.localIdentity()

        let pairingSession = ActivePairingSession(ttl: 300)
        final class PeerBox: @unchecked Sendable { var peer: PairedPeer? }
        let pairedBox = PeerBox()

        let server = ServerHandshakeMachine(
            localIdentity: serverId,
            serverName: "Test Mac",
            trustStore: serverStore,
            pairingProvider: { pairingSession },
            onPairingConsumed: { pairedBox.peer = $0 }
        )

        let client = ClientHandshakeMachine(
            localIdentity: clientId,
            clientName: "Test iPhone",
            expectedServerId: serverId.deviceId,
            expectedServerPublicKey: serverId.publicKeyData,
            pairingSecret: pairingSession.secret
        )

        guard case .clientHello(let ch) = client.startClientHello() else {
            return XCTFail("Expected clientHello")
        }
        guard case .serverHello(let sh) = try server.processClientHello(ch) else {
            return XCTFail("Expected serverHello")
        }
        guard case .clientAuth(let ca) = try client.processServerHello(sh) else {
            return XCTFail("Expected clientAuth")
        }
        guard case .serverReady(let ready) = try server.processClientAuth(ca) else {
            return XCTFail("Expected serverReady")
        }

        XCTAssertTrue(ready.pairedNow)
        XCTAssertEqual(pairedBox.peer?.id, clientId.deviceId)
        XCTAssertEqual(serverStore.peer(id: clientId.deviceId)?.identityPublicKey, clientId.publicKeyData)

        let clientCipher = try XCTUnwrap(client.cipher)
        let serverCipher = try XCTUnwrap(server.cipher)

        // Bidirectional AEAD encrypted messages
        let msg1 = Data("lock-screen-command".utf8)
        let sealed1 = try clientCipher.seal(msg1)
        XCTAssertNotEqual(sealed1, msg1)
        XCTAssertEqual(try serverCipher.open(sealed1), msg1)

        let msg2 = Data("status-snapshot-ok".utf8)
        let sealed2 = try serverCipher.seal(msg2)
        XCTAssertEqual(try clientCipher.open(sealed2), msg2)

        // Replay attack must fail with sequenceMismatch
        XCTAssertThrowsError(try serverCipher.open(sealed1)) { err in
            XCTAssertEqual(err as? CaffeinateCryptoError, .sequenceMismatch(expected: 1, received: 0))
        }

        // Ciphertext tampering must fail AEAD authentication
        var tampered = try clientCipher.seal(Data("set-awake".utf8))
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try serverCipher.open(tampered)) { err in
            XCTAssertEqual(err as? CaffeinateCryptoError, .invalidCiphertext)
        }
    }

    func testMITMServerIdentityKeyMismatchRejected() throws {
        let realServerStore = TrustStore(storage: InMemorySecureStorage())
        let mitmServerStore = TrustStore(storage: InMemorySecureStorage())
        let clientStore = TrustStore(storage: InMemorySecureStorage())

        let pairingSession = ActivePairingSession(ttl: 300)

        // Client pinned REAL server's public key from QR code
        let client = ClientHandshakeMachine(
            localIdentity: clientStore.localIdentity(),
            clientName: "Test iPhone",
            expectedServerId: realServerStore.localIdentity().deviceId,
            expectedServerPublicKey: realServerStore.localIdentity().publicKeyData,
            pairingSecret: pairingSession.secret
        )

        // Attacker tries to answer with its own Ed25519 identity
        let mitmServer = ServerHandshakeMachine(
            localIdentity: mitmServerStore.localIdentity(),
            serverName: "Fake-Mac",
            trustStore: mitmServerStore,
            pairingProvider: { pairingSession },
            onPairingConsumed: { _ in }
        )

        guard case .clientHello(let ch) = client.startClientHello() else { return XCTFail() }
        guard case .serverHello(let sh) = try mitmServer.processClientHello(ch) else { return XCTFail() }

        XCTAssertThrowsError(try client.processServerHello(sh)) { error in
            XCTAssertEqual(error as? CaffeinateCryptoError, .identityKeyMismatch)
        }
    }

    func testUnauthorizedUnpairedClientRejected() throws {
        let serverStore = TrustStore(storage: InMemorySecureStorage())
        let rogueClientStore = TrustStore(storage: InMemorySecureStorage())

        let server = ServerHandshakeMachine(
            localIdentity: serverStore.localIdentity(),
            serverName: "Test Mac",
            trustStore: serverStore,
            pairingProvider: { nil },
            onPairingConsumed: { _ in }
        )

        let rogueClient = ClientHandshakeMachine(
            localIdentity: rogueClientStore.localIdentity(),
            clientName: "Rogue-iPhone",
            expectedServerId: serverStore.localIdentity().deviceId,
            expectedServerPublicKey: serverStore.localIdentity().publicKeyData,
            pairingSecret: nil
        )

        guard case .clientHello(let ch) = rogueClient.startClientHello() else { return XCTFail() }
        XCTAssertThrowsError(try server.processClientHello(ch)) { error in
            XCTAssertEqual(error as? CaffeinateCryptoError, .unauthorizedPeer)
        }
    }
}
