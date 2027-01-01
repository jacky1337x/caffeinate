import Foundation
import XCTest
@testable import CaffeinateCore

final class TrustStoreTests: XCTestCase {
    private let domain = "com.caffeinate.test.restore." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: domain)!
    private let storage = InMemorySecureStorage()
    private let peer = PairedPeer(id: UUID(), name: "Test phone", identityPublicKey: DeviceIdentity().publicKeyData)
    private let identityKey = "local-device-identity-v1"
    private let peersKey = "trusted-peers-v1"

    override func tearDown() {
        defaults.removePersistentDomain(forName: domain)
        super.tearDown()
    }

    private func open(_ writable: Bool) throws -> TrustStore {
        try TrustStore(validating: storage, defaults: defaults, allowCreation: writable)
    }

    func testFirstUseIsLazyAndBackgroundDoesNotProvision() throws {
        let app = try open(true)
        let service = try open(false)
        XCTAssertFalse(app.hasStoredIdentity)
        XCTAssertFalse(service.hasStoredIdentity)
        XCTAssertThrowsError(try service.prepareIdentity())
        service.upsertPeer(peer)
        XCTAssertNil(try storage.loadData(for: identityKey))
        XCTAssertNil(try storage.loadData(for: peersKey))
        let identity = try app.prepareIdentity()
        XCTAssertTrue(app.hasStoredIdentity)
        app.upsertPeer(peer)
        let restored = try open(false)
        XCTAssertEqual(try restored.prepareIdentity().deviceId, identity.deviceId)
        XCTAssertEqual(try restored.prepareIdentity().publicKeyData, identity.publicKeyData)
        XCTAssertEqual(restored.allPeers(), [peer])
        let marker = try XCTUnwrap(defaults.persistentDomain(forName: domain))
        XCTAssertEqual(marker.count, 2)
        XCTAssertTrue(marker.values.allSatisfy { $0 as? Bool == true })
    }

    func testMissingRecordsDoNotReinitializeEitherOwner() throws {
        let app = try open(true)
        let identity = try app.prepareIdentity()
        app.upsertPeer(peer)
        let peers = try XCTUnwrap(storage.loadData(for: peersKey))
        let original = try XCTUnwrap(storage.loadData(for: identityKey))
        try storage.deleteData(for: peersKey)
        XCTAssertThrowsError(try open(true))
        XCTAssertThrowsError(try open(false))
        try storage.deleteData(for: identityKey)
        XCTAssertThrowsError(try open(true))
        XCTAssertThrowsError(try open(false))
        XCTAssertNil(try storage.loadData(for: identityKey))
        XCTAssertNil(try storage.loadData(for: peersKey))
        try storage.saveData(original, for: identityKey)
        try storage.saveData(peers, for: peersKey)
        let recovered = try open(true)
        XCTAssertEqual(try recovered.prepareIdentity().deviceId, identity.deviceId)
        XCTAssertEqual(recovered.allPeers(), [peer])
        recovered.removeAllPeers()
        XCTAssertTrue(try open(false).allPeers().isEmpty)
    }

    func testUnreadableOrDeniedRecordsNeverBecomeEmptyWritableTrust() throws {
        let app = try open(true)
        try app.prepareIdentity()
        app.upsertPeer(peer)
        for key in [identityKey, peersKey] {
            let denied = FaultStorage(base: storage, denied: key)
            let original = try XCTUnwrap(storage.loadData(for: key))
            for writable in [true, false] {
                XCTAssertThrowsError(try TrustStore(validating: denied, defaults: defaults, allowCreation: writable))
            }
            let legacy = TrustStore(storage: denied)
            XCTAssertThrowsError(try legacy.prepareIdentity())
            _ = legacy.localIdentity()
            legacy.removeAllPeers()
            XCTAssertEqual(try storage.loadData(for: key), original)
            try storage.saveData(Data([0]), for: key)
            XCTAssertThrowsError(try open(false))
            XCTAssertThrowsError(try open(true))
            XCTAssertEqual(try storage.loadData(for: key), Data([0]))
            try storage.saveData(original, for: key)
            XCTAssertEqual(try open(false).allPeers(), [peer])
        }
    }

    func testFailedOrRacingCreationCannotReplaceIdentity() throws {
        let readOnly = FaultStorage(base: storage, denied: nil)
        let app = try TrustStore(validating: readOnly, defaults: defaults, allowCreation: true)
        XCTAssertThrowsError(try app.prepareIdentity())
        XCTAssertFalse(app.hasStoredIdentity)
        XCTAssertNil(try storage.loadData(for: identityKey))
        let stale = try open(true)
        try storage.insertData(Data([99]), for: identityKey)
        XCTAssertThrowsError(try stale.prepareIdentity())
        XCTAssertThrowsError(try storage.insertData(Data([0]), for: identityKey))
        XCTAssertEqual(try storage.loadData(for: identityKey), Data([99]))
    }

    func testLegacyPairingMigratesOnlyAfterCompleteValidation() throws {
        let old = TrustStore(storage: storage)
        let identity = old.localIdentity()
        old.upsertPeer(peer)
        let stored = try XCTUnwrap(storage.loadData(for: peersKey))
        let malformed = PairedPeer(id: UUID(), name: "Invalid", identityPublicKey: Data([1]))
        for list in [[malformed], [peer, peer]] {
            try storage.saveData(JSONEncoder().encode(list), for: peersKey)
            XCTAssertThrowsError(try open(true))
            XCTAssertThrowsError(try open(false))
            XCTAssertTrue(defaults.persistentDomain(forName: domain)?.isEmpty ?? true)
        }
        try storage.saveData(stored, for: peersKey)
        let restored = try open(false)
        XCTAssertEqual(restored.localIdentity().publicKeyData, identity.publicKeyData)
        XCTAssertEqual(restored.allPeers(), [peer])
        try storage.deleteData(for: identityKey)
        try storage.deleteData(for: peersKey)
        XCTAssertThrowsError(try open(true))
    }

    func testHiddenListIsNeverReplacedByFirstPairing() throws {
        let app = try open(true)
        try app.prepareIdentity()
        let existing = try JSONEncoder().encode([peer])
        try storage.saveData(existing, for: peersKey)
        let other = PairedPeer(id: UUID(), name: "Other", identityPublicKey: DeviceIdentity().publicKeyData)
        XCTAssertThrowsError(try app.recordAuthenticatedPeer(other, pairing: true))
        XCTAssertTrue(app.allPeers().isEmpty)
        XCTAssertEqual(try storage.loadData(for: peersKey), existing)
        XCTAssertEqual(try open(false).allPeers(), [peer])
    }

    func testFailedRevocationSurvivesMissingRecordsAndServiceRelaunch() throws {
        let app = try open(true)
        try app.prepareIdentity()
        let other = PairedPeer(id: UUID(), name: "Other", identityPublicKey: DeviceIdentity().publicKeyData)
        app.upsertPeer(peer)
        app.upsertPeer(other)
        let denied = FaultStorage(base: storage, denied: nil)
        let restricted = try TrustStore(validating: denied, defaults: defaults, allowCreation: true)
        restricted.removePeer(id: peer.id)
        XCTAssertNil(restricted.peer(id: peer.id))
        XCTAssertTrue(restricted.hasUnsavedRevocations)
        XCTAssertFalse(restricted.retryRevocations())
        XCTAssertThrowsError(try restricted.recordAuthenticatedPeer(peer, pairing: false))
        let previous = try XCTUnwrap(storage.loadData(for: peersKey))
        try storage.deleteData(for: peersKey)
        XCTAssertThrowsError(try open(false))
        try storage.saveData(previous, for: peersKey)
        let service = try TrustStore(validating: denied, defaults: defaults, allowCreation: false)
        XCTAssertTrue(service.hasUnsavedRevocations)
        XCTAssertEqual(service.allPeers(), [other])
        XCTAssertThrowsError(try service.recordAuthenticatedPeer(peer, pairing: true))
        let recovered = try open(false)
        XCTAssertFalse(recovered.hasUnsavedRevocations)
        XCTAssertEqual(recovered.allPeers(), [other])
        XCTAssertEqual(try open(true).allPeers(), [other])
        XCTAssertEqual(try TrustStore(restoring: storage).allPeers(), [other])
    }

    func testFailedPairingWriteDoesNotConfirmHandshake() throws {
        let id = try open(true).prepareIdentity()
        let denied = FaultStorage(base: storage, denied: nil)
        let local = try TrustStore(validating: denied, defaults: defaults, allowCreation: true)
        let pairing = ActivePairingSession(ttl: 90)
        let server = ServerHandshakeMachine(
            localIdentity: id, serverName: "Test", trustStore: local, pairingProvider: { pairing },
            onPairingConsumed: { _ in XCTFail("Pairing must not be consumed on failed persistence.") }
        )
        let client = ClientHandshakeMachine(localIdentity: DeviceIdentity(), clientName: "Phone",
            expectedServerId: id.deviceId, expectedServerPublicKey: id.publicKeyData, pairingSecret: pairing.secret)
        guard case .clientHello(let hello) = client.startClientHello(),
              case .serverHello(let response) = try server.processClientHello(hello),
              case .clientAuth(let auth) = try client.processServerHello(response) else {
            return XCTFail("Expected handshake to reach the storage step")
        }
        XCTAssertThrowsError(try server.processClientAuth(auth))
        XCTAssertNil(server.authenticatedPeer)
        XCTAssertNil(server.cipher)
        XCTAssertTrue(local.allPeers().isEmpty)
        XCTAssertNil(try storage.loadData(for: peersKey))
    }

    private struct FaultStorage: SecureKeyStorage {
        let base: InMemorySecureStorage
        let denied: String?
        func loadData(for key: String) throws -> Data? {
            guard key != denied else { throw CocoaError(.fileReadNoPermission) }
            return try base.loadData(for: key)
        }
        func saveData(_ data: Data, for key: String) throws {
            if denied == nil { throw CocoaError(.fileWriteNoPermission) }
            try base.saveData(data, for: key)
        }
        func deleteData(for key: String) throws { throw CocoaError(.fileWriteNoPermission) }
    }
}
