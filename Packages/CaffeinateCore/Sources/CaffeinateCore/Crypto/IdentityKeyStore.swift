import CryptoKit
import Foundation
import Security

/// Deterministic short human-readable key fingerprint (`XXXX-XXXX-XXXX-XXXX`).
public enum KeyFingerprint {
    public static func format(publicKeyData: Data) -> String {
        let digest = SHA256.hash(data: publicKeyData)
        let bytes = Array(digest.prefix(8))
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        var parts: [String] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            parts.append(String(hex[idx..<next]))
            idx = next
        }
        return parts.joined(separator: "-")
    }
}

/// Persistent Ed25519 identity for a Mac host or iOS client.
public struct DeviceIdentity: Sendable {
    public let deviceId: UUID
    public let signingPrivateKey: Curve25519.Signing.PrivateKey

    public var publicKeyData: Data {
        signingPrivateKey.publicKey.rawRepresentation
    }

    public var fingerprint: String {
        KeyFingerprint.format(publicKeyData: publicKeyData)
    }

    public init(deviceId: UUID = UUID(), signingPrivateKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey()) {
        self.deviceId = deviceId
        self.signingPrivateKey = signingPrivateKey
    }
}

/// A trusted peer whose Ed25519 identity public key has been pinned during QR pairing.
public struct PairedPeer: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    /// Pinned 32-byte Ed25519 public key.
    public let identityPublicKey: Data
    public let pairedAt: Date
    public var lastSeenAt: Date?
    public var lastHost: String?
    public var lastPort: UInt16?

    public var fingerprint: String {
        KeyFingerprint.format(publicKeyData: identityPublicKey)
    }

    public init(
        id: UUID,
        name: String,
        identityPublicKey: Data,
        pairedAt: Date = Date(),
        lastSeenAt: Date? = nil,
        lastHost: String? = nil,
        lastPort: UInt16? = nil
    ) {
        self.id = id
        self.name = name
        self.identityPublicKey = identityPublicKey
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.lastHost = lastHost
        self.lastPort = lastPort
    }
}

/// Abstraction for persisting identity keys and paired devices (Keychain in production, in-memory in tests).
public protocol SecureKeyStorage: Sendable {
    func loadData(for key: String) throws -> Data?
    func saveData(_ data: Data, for key: String) throws
    /// Create a new record without replacing an existing value.
    func insertData(_ data: Data, for key: String) throws
    func deleteData(for key: String) throws
}

public extension SecureKeyStorage {
    func insertData(_ data: Data, for key: String) throws {
        guard try loadData(for: key) == nil else { throw KeychainError.osStatus(errSecDuplicateItem) }
        try saveData(data, for: key)
    }
}

/// Apple Keychain-backed storage using `kSecClassGenericPassword`.
public final class KeychainStorage: SecureKeyStorage, @unchecked Sendable {
    private let service: String
    private let lock = NSLock()

    public init(service: String) {
        self.service = service
    }

    public func loadData(for key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.osStatus(status)
        }
        guard let data = item as? Data else { throw KeychainError.osStatus(errSecDecode) }
        return data
    }

    /// The item could have become visible since the initial lookup. Never
    /// use an update-or-insert operation to provision the local identity.
    public func insertData(_ data: Data, for key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try add(data, for: key)
    }

    private func add(_ data: Data, for key: String) throws {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.osStatus(status) }
    }

    public func saveData(_ data: Data, for key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            try add(data, for: key)
        } else if updateStatus != errSecSuccess {
            throw KeychainError.osStatus(updateStatus)
        }
    }

    public func deleteData(for key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.osStatus(status)
        }
    }
}

public enum KeychainError: Error, LocalizedError, Sendable {
    case osStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .osStatus(let code):
            return String(localized: "Keychain error (OSStatus \(String(code)))", bundle: .module)
        }
    }
}

/// Thread-safe in-memory storage for unit & integration tests (and fallback if Keychain is unavailable).
public final class InMemorySecureStorage: SecureKeyStorage, @unchecked Sendable {
    private var store: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func loadData(for key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return store[key]
    }

    public func insertData(_ data: Data, for key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard store[key] == nil else { throw KeychainError.osStatus(errSecDuplicateItem) }
        store[key] = data
    }

    public func saveData(_ data: Data, for key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        store[key] = data
    }

    public func deleteData(for key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        store.removeValue(forKey: key)
    }
}

/// Manages local Ed25519 identity and the trusted peer allowlist.
public final class TrustStore: @unchecked Sendable {
    private struct StoredIdentity: Codable {
        let deviceId: UUID
        let rawPrivateKey: Data
    }

    private let storage: any SecureKeyStorage
    private let identityKey = "local-device-identity-v1"
    private let peersKey = "trusted-peers-v1"
    private let lock = NSLock()

    // The Mac app and its service share these two presence flags. They
    // never contain keys, peer identifiers, names or pairing material.
    private static let hadIdentity = "caffeinate.trust.hadIdentity"
    private static let hadPeers = "caffeinate.trust.hadPeers"
    // A failed revocation must survive process changes. Only the opaque
    // local ID of each affected peer is retained until Keychain confirms it.
    private static let revocations = "caffeinate.trust.pendingRevocations"
    private var pending = Set<UUID>()
    private var hasPeerRecord = false
    private let defaults: UserDefaults?
    private let allowCreation: Bool
    private var cachedIdentity: DeviceIdentity?
    private var fallbackIdentity: DeviceIdentity?
    private var cachedPeers: [UUID: PairedPeer] = [:]
    private var unavailable = false

    public init(storage: any SecureKeyStorage) {
        self.storage = storage
        defaults = nil
        allowCreation = true
        do { try loadPeers() }
        catch { unavailable = true }
    }

    public convenience init(restoring storage: any SecureKeyStorage) throws {
        try self.init(validating: storage, defaults: nil, allowCreation: false)
    }

    /// A Keychain item hidden from one executable can look like a missing
    /// record. Both session owners must validate the entire set before use.
    public init(validating storage: any SecureKeyStorage, defaults: UserDefaults?, allowCreation: Bool) throws {
        self.storage = storage
        self.defaults = defaults
        self.allowCreation = allowCreation
        try loadPeers()
        cachedIdentity = try readIdentity()
        if let records = defaults?.object(forKey: Self.revocations) {
            guard let ids = records as? [String] else { throw CaffeinateCryptoError.invalidKeyData }
            for value in ids {
                guard let id = UUID(uuidString: value) else { throw CaffeinateCryptoError.invalidKeyData }
                pending.insert(id)
            }
        }
        guard cachedIdentity != nil || (cachedPeers.isEmpty && defaults?.bool(forKey: Self.hadIdentity) != true),
              !cachedPeers.isEmpty || defaults?.bool(forKey: Self.hadPeers) != true || !pending.isEmpty,
              pending.isEmpty || (hasPeerRecord && cachedIdentity != nil) else {
            throw CaffeinateCryptoError.identityKeyMismatch
        }
        if cachedIdentity != nil { defaults?.set(true, forKey: Self.hadIdentity) }
        if !cachedPeers.isEmpty { defaults?.set(true, forKey: Self.hadPeers) }
        for id in pending { cachedPeers.removeValue(forKey: id) }
        retryRevocations()
    }

    private func readIdentity() throws -> DeviceIdentity? {
        guard let raw = try storage.loadData(for: identityKey) else { return nil }
        let stored = try JSONDecoder().decode(StoredIdentity.self, from: raw)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: stored.rawPrivateKey)
        return DeviceIdentity(deviceId: stored.deviceId, signingPrivateKey: key)
    }

    public var hasStoredIdentity: Bool {
        lock.withLock { cachedIdentity != nil }
    }

    /// Provision lazily in the application only. A denied read, malformed
    /// record, concurrent creation or failed save must stop remote startup.
    @discardableResult
    public func prepareIdentity() throws -> DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        guard !unavailable else { throw CaffeinateCryptoError.invalidKeyData }
        if let cachedIdentity { return cachedIdentity }
        guard allowCreation else { throw CaffeinateCryptoError.unauthorizedPeer }
        do {
            let identity: DeviceIdentity
            if let existing = try readIdentity() {
                identity = existing
            } else {
                guard cachedPeers.isEmpty else { throw CaffeinateCryptoError.identityKeyMismatch }
                identity = DeviceIdentity()
                let record = StoredIdentity(deviceId: identity.deviceId,
                                            rawPrivateKey: identity.signingPrivateKey.rawRepresentation)
                try storage.insertData(JSONEncoder().encode(record), for: identityKey)
            }
            cachedIdentity = identity
            defaults?.set(true, forKey: Self.hadIdentity)
            return identity
        } catch {
            unavailable = true
            throw error
        }
    }

    /// Source-compatible for callers displaying local-only state. A temporary
    /// value must never become a Keychain record or authorize storage writes.
    public func localIdentity() -> DeviceIdentity {
        if let identity = try? prepareIdentity() { return identity }
        return lock.withLock {
            if let fallbackIdentity { return fallbackIdentity }
            let temporary = DeviceIdentity()
            fallbackIdentity = temporary
            return temporary
        }
    }

    public func allPeers() -> [PairedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return cachedPeers.values.sorted { ($0.lastSeenAt ?? $0.pairedAt) > ($1.lastSeenAt ?? $1.pairedAt) }
    }

    public func peer(id: UUID) -> PairedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return cachedPeers[id]
    }

    public func upsertPeer(_ peer: PairedPeer) {
        lock.withLock {
            guard !unavailable, allowCreation || cachedPeers[peer.id]?.identityPublicKey == peer.identityPublicKey,
                  !pending.contains(peer.id) else { return }
            let previous = cachedPeers.updateValue(peer, forKey: peer.id)
            if !persistPeers() { cachedPeers[peer.id] = previous }
        }
    }

    /// Recheck the pin under the same lock as persistence. A revoked peer
    /// cannot be added back by a reconnect that was already in flight.
    @discardableResult
    func recordAuthenticatedPeer(_ peer: PairedPeer, pairing: Bool,
                                 deferReconnectMetadata: Bool = false) throws -> PairedPeer {
        try lock.withLock {
            guard !unavailable, cachedIdentity != nil, !pending.contains(peer.id) else {
                throw CaffeinateCryptoError.unauthorizedPeer
            }
            let previous = cachedPeers[peer.id]
            var authenticated = peer
            if let previous {
                guard previous.identityPublicKey == peer.identityPublicKey else {
                    throw CaffeinateCryptoError.identityKeyMismatch
                }
                if pairing {
                    authenticated.lastHost = peer.lastHost ?? previous.lastHost
                    authenticated.lastPort = peer.lastPort ?? previous.lastPort
                } else {
                    // Only a remembered direct address replaces the host/port
                    // pair. Other routes preserve the latest committed hints.
                    authenticated = previous
                    authenticated.name = peer.name
                    let seen = peer.lastSeenAt ?? Date()
                    authenticated.lastSeenAt = max(previous.lastSeenAt ?? seen, seen)
                    if let host = peer.lastHost, let port = peer.lastPort {
                        authenticated.lastHost = host
                        authenticated.lastPort = port
                    }
                    if deferReconnectMetadata { return authenticated }
                }
            } else if !pairing || !allowCreation {
                throw CaffeinateCryptoError.unauthorizedPeer
            }
            cachedPeers[peer.id] = authenticated
            // A reconnect may proceed without saving optional last-seen
            // metadata. A new pairing must be durable before confirmation.
            if !persistPeers() && previous == nil {
                cachedPeers.removeValue(forKey: peer.id)
                throw CaffeinateCryptoError.unauthorizedPeer
            }
            return authenticated
        }
    }

    public var hasUnsavedRevocations: Bool { lock.withLock { !pending.isEmpty } }

    @discardableResult
    public func retryRevocations() -> Bool {
        lock.withLock { pending.isEmpty || persistPeers() }
    }

    public func removePeer(id: UUID) {
        lock.withLock {
            guard cachedPeers.removeValue(forKey: id) != nil else { return }
            pending.insert(id)
            saveRevocations()
        }
    }

    public func removeAllPeers() {
        lock.withLock {
            pending.formUnion(cachedPeers.keys)
            cachedPeers.removeAll()
            if !pending.isEmpty { saveRevocations() }
        }
    }

    private func saveRevocations() {
        defaults?.set(pending.map(\.uuidString), forKey: Self.revocations)
        persistPeers()
    }

    public func markPeerSeen(id: UUID, name: String? = nil, host: String? = nil, port: UInt16? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !unavailable, var existing = cachedPeers[id] else { return }
        existing.lastSeenAt = Date()
        if let name { existing.name = name }
        if let host { existing.lastHost = host }
        if let port { existing.lastPort = port }
        cachedPeers[id] = existing
        persistPeers()
    }

    /// Keep the presence marker in the same write order as the saved list.
    @discardableResult
    private func persistPeers() -> Bool {
        guard !unavailable else { return false }
        do {
            let data = try JSONEncoder().encode(Array(cachedPeers.values))
            if hasPeerRecord { try storage.saveData(data, for: peersKey) }
            else { try storage.insertData(data, for: peersKey) }
            hasPeerRecord = true
            defaults?.set(!cachedPeers.isEmpty, forKey: Self.hadPeers)
            if !pending.isEmpty {
                pending.removeAll()
                defaults?.removeObject(forKey: Self.revocations)
            }
            return true
        } catch { return false }
    }

    private func loadPeers() throws {
        guard let data = try storage.loadData(for: peersKey) else { return }
        let list = try JSONDecoder().decode([PairedPeer].self, from: data)
        var peers: [UUID: PairedPeer] = [:]
        for peer in list {
            guard peer.identityPublicKey.count == 32 else { throw CaffeinateCryptoError.invalidKeyData }
            guard peers[peer.id] == nil else { throw CaffeinateCryptoError.identityKeyMismatch }
            peers[peer.id] = peer
        }
        cachedPeers = peers
        hasPeerRecord = true
    }
}
