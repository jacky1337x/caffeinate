import CryptoKit
import Foundation
import Security

public enum CaffeinateCryptoError: Error, LocalizedError, Equatable, Sendable {
    case invalidPairingPayload
    case pairingExpired
    case unsupportedProtocolVersion(Int)
    case unauthorizedPeer
    case identityKeyMismatch
    case invalidSignature
    case invalidPairingProof
    case invalidKeyData
    case invalidCiphertext
    case sequenceMismatch(expected: UInt64, received: UInt64)
    case sequenceExhausted
    case handshakeNotComplete

    public var errorDescription: String? {
        switch self {
        case .invalidPairingPayload:
            return String(localized: "Invalid QR code or pairing code.", bundle: .module)
        case .pairingExpired:
            return String(localized: "The pairing code has expired. Generate a new one on your Mac.", bundle: .module)
        case .unsupportedProtocolVersion(let v):
            return String(localized: "Unsupported protocol version (\(String(v))).", bundle: .module)
        case .unauthorizedPeer:
            return String(localized: "This device is unpaired or no longer trusted.", bundle: .module)
        case .identityKeyMismatch:
            return String(localized: "The device’s public key has changed. The connection was closed for your protection.", bundle: .module)
        case .invalidSignature:
            return String(localized: "Signature verification failed.", bundle: .module)
        case .invalidPairingProof:
            return String(localized: "Pairing verification failed. Scan the code again.", bundle: .module)
        case .invalidKeyData:
            return String(localized: "Invalid key length or format.", bundle: .module)
        case .invalidCiphertext:
            return String(localized: "The encrypted frame failed authentication.", bundle: .module)
        case .sequenceMismatch(let expected, let received):
            return String(localized: "Unexpected message sequence. Expected \(String(expected)), received \(String(received)). The message may be duplicated or out of order.", bundle: .module)
        case .sequenceExhausted:
            return String(localized: "Session sequence numbers exhausted. Reconnect to start a new session.", bundle: .module)
        case .handshakeNotComplete:
            return String(localized: "The encrypted handshake is incomplete.", bundle: .module)
        }
    }
}

/// Cryptographically secure random bytes helper.
public enum SecureRandom {
    public static func bytes(count: Int) -> Data {
        var buffer = Data(count: count)
        let status = buffer.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return buffer
    }
}

/// Pure CryptoKit primitives for the Caffeinate LAN E2EE handshake:
/// - Ephemeral X25519 ECDH (Forward Secrecy)
/// - Mutual Ed25519 identity authentication pinned out-of-band via QR code
/// - HMAC-SHA256 pairing proof bound to the ephemeral key & nonce
/// - HKDF-SHA256 directional key derivation
/// - ChaCha20-Poly1305 AEAD with monotonic 64-bit counter nonces
public enum E2EEHandshakeCrypto {
    public static let protocolVersion = 1

    public static func computePairingProof(
        pairingSecret: Data,
        clientId: UUID,
        clientIdentityPublicKey: Data,
        clientEphemeralPublicKey: Data,
        clientNonce: Data
    ) -> Data {
        let key = SymmetricKey(data: pairingSecret)
        var material = Data("Caffeinate-Pair-v1|".utf8)
        material.append(uuidBytes(clientId))
        material.append(clientIdentityPublicKey)
        material.append(clientEphemeralPublicKey)
        material.append(clientNonce)
        return Data(HMAC<SHA256>.authenticationCode(for: material, using: key))
    }

    public static func verifyPairingProof(
        _ proof: Data,
        pairingSecret: Data,
        clientId: UUID,
        clientIdentityPublicKey: Data,
        clientEphemeralPublicKey: Data,
        clientNonce: Data
    ) -> Bool {
        let key = SymmetricKey(data: pairingSecret)
        var material = Data("Caffeinate-Pair-v1|".utf8)
        material.append(uuidBytes(clientId))
        material.append(clientIdentityPublicKey)
        material.append(clientEphemeralPublicKey)
        material.append(clientNonce)
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: material, using: key)
    }

    public static func computeTranscriptDigest(
        clientHello: ClientHello,
        serverId: UUID,
        serverIdentityPublicKey: Data,
        serverEphemeralPublicKey: Data,
        serverNonce: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("Caffeinate-Handshake-v1|".utf8))
        var versionBE = UInt32(clientHello.protocolVersion).bigEndian
        hasher.update(data: Data(bytes: &versionBE, count: 4))
        hasher.update(data: uuidBytes(clientHello.clientId))
        hasher.update(data: clientHello.clientIdentityPublicKey)
        hasher.update(data: clientHello.clientEphemeralPublicKey)
        hasher.update(data: clientHello.clientNonce)
        hasher.update(data: uuidBytes(serverId))
        hasher.update(data: serverIdentityPublicKey)
        hasher.update(data: serverEphemeralPublicKey)
        hasher.update(data: serverNonce)
        return Data(hasher.finalize())
    }

    public static func clientAuthDigest(transcriptDigest: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: transcriptDigest)
        hasher.update(data: Data("|client-auth-v1".utf8))
        return Data(hasher.finalize())
    }

    public static func deriveSessionKeys(
        sharedSecret: SharedSecret,
        clientNonce: Data,
        serverNonce: Data,
        transcriptDigest: Data
    ) -> (clientToServer: SymmetricKey, serverToClient: SymmetricKey) {
        var saltHash = SHA256()
        saltHash.update(data: clientNonce)
        saltHash.update(data: serverNonce)
        let salt = Data(saltHash.finalize())

        var c2sInfo = Data("Caffeinate-v1-C2S|".utf8)
        c2sInfo.append(transcriptDigest)
        let c2sKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: c2sInfo,
            outputByteCount: 32
        )

        var s2cInfo = Data("Caffeinate-v1-S2C|".utf8)
        s2cInfo.append(transcriptDigest)
        let s2cKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: s2cInfo,
            outputByteCount: 32
        )

        return (c2sKey, s2cKey)
    }

    private static func uuidBytes(_ uuid: UUID) -> Data {
        var raw = uuid.uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }
}

/// Stateful ChaCha20-Poly1305 authenticated record cipher with strict monotonic sequence counters.
/// Each direction uses its own independent 256-bit key and 64-bit sequence counter.
public final class E2EERecordCipher: @unchecked Sendable {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let transcriptBinding: Data
    private var sendSequence: UInt64 = 0
    private var expectedReceiveSequence: UInt64 = 0
    private let lock = NSLock()

    public init(sendKey: SymmetricKey, receiveKey: SymmetricKey, transcriptBinding: Data) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
        self.transcriptBinding = transcriptBinding
    }

    /// Encrypts plaintext into `[8-byte seq BE][ciphertext + 16-byte Poly1305 tag]`.
    public func seal(_ plaintext: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard sendSequence < UInt64.max - 1 else {
            throw CaffeinateCryptoError.sequenceExhausted
        }
        let seq = sendSequence
        sendSequence += 1

        let nonce = try makeNonce(sequence: seq)
        let aad = makeAAD(sequence: seq)
        let sealed = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad)

        var out = Data(capacity: 8 + sealed.ciphertext.count + sealed.tag.count)
        var seqBE = seq.bigEndian
        out.append(Data(bytes: &seqBE, count: 8))
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Decrypts `[8-byte seq BE][ciphertext + 16-byte Poly1305 tag]` and verifies sequence & AEAD tag.
    public func open(_ record: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        // Minimum record: 8 bytes seq + 0 bytes ciphertext + 16 bytes tag = 24 bytes
        guard record.count >= 24 else {
            throw CaffeinateCryptoError.invalidCiphertext
        }

        let seq: UInt64 = record.prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
        guard seq == expectedReceiveSequence else {
            throw CaffeinateCryptoError.sequenceMismatch(expected: expectedReceiveSequence, received: seq)
        }

        let ciphertextEnd = record.count - 16
        let ciphertext = record[record.startIndex + 8 ..< record.startIndex + ciphertextEnd]
        let tag = record[record.startIndex + ciphertextEnd ..< record.endIndex]

        let nonce = try makeNonce(sequence: seq)
        let aad = makeAAD(sequence: seq)

        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plaintext = try ChaChaPoly.open(box, using: receiveKey, authenticating: aad)
            expectedReceiveSequence += 1
            return plaintext
        } catch {
            throw CaffeinateCryptoError.invalidCiphertext
        }
    }

    private func makeNonce(sequence: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        // First 4 bytes zero, last 8 bytes big-endian monotonic counter
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    private func makeAAD(sequence: UInt64) -> Data {
        var aad = Data(capacity: 8 + transcriptBinding.count)
        var seqBE = sequence.bigEndian
        aad.append(Data(bytes: &seqBE, count: 8))
        aad.append(transcriptBinding)
        return aad
    }
}

// MARK: - Active Pairing Session (Mac Side)

public struct ActivePairingSession: Sendable {
    public let secret: Data
    public let expiresAt: Date

    public init(ttl: TimeInterval = 300) {
        self.secret = SecureRandom.bytes(count: 32)
        self.expiresAt = Date().addingTimeInterval(ttl)
    }

    public var isExpired: Bool {
        Date() >= expiresAt
    }
}

// MARK: - Handshake State Machines

/// Client-side E2EE handshake driver (iOS -> Mac).
public final class ClientHandshakeMachine: @unchecked Sendable {
    private let localIdentity: DeviceIdentity
    private let clientName: String
    private let expectedServerPublicKey: Data
    private let expectedServerId: UUID?
    private let pairingSecret: Data?

    private let ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
    private let clientNonce = SecureRandom.bytes(count: 32)
    private var sentClientHello: ClientHello?

    public private(set) var verifiedServerPeer: PairedPeer?
    public private(set) var cipher: E2EERecordCipher?

    public init(
        localIdentity: DeviceIdentity,
        clientName: String,
        expectedServerId: UUID?,
        expectedServerPublicKey: Data,
        pairingSecret: Data?
    ) {
        self.localIdentity = localIdentity
        self.clientName = clientName
        self.expectedServerId = expectedServerId
        self.expectedServerPublicKey = expectedServerPublicKey
        self.pairingSecret = pairingSecret
    }

    public func startClientHello() -> HandshakeMessage {
        let ephemeralPub = ephemeralPrivateKey.publicKey.rawRepresentation
        let proof: Data? = pairingSecret.map { secret in
            E2EEHandshakeCrypto.computePairingProof(
                pairingSecret: secret,
                clientId: localIdentity.deviceId,
                clientIdentityPublicKey: localIdentity.publicKeyData,
                clientEphemeralPublicKey: ephemeralPub,
                clientNonce: clientNonce
            )
        }
        let hello = ClientHello(
            protocolVersion: E2EEHandshakeCrypto.protocolVersion,
            clientId: localIdentity.deviceId,
            clientName: clientName,
            clientIdentityPublicKey: localIdentity.publicKeyData,
            clientEphemeralPublicKey: ephemeralPub,
            clientNonce: clientNonce,
            pairingProof: proof
        )
        self.sentClientHello = hello
        return .clientHello(hello)
    }

    public func processServerHello(_ serverHello: ServerHello) throws -> HandshakeMessage {
        guard let clientHello = sentClientHello else {
            throw CaffeinateCryptoError.handshakeNotComplete
        }
        guard serverHello.protocolVersion == E2EEHandshakeCrypto.protocolVersion else {
            throw CaffeinateCryptoError.unsupportedProtocolVersion(serverHello.protocolVersion)
        }
        if let expectedId = expectedServerId, serverHello.serverId != expectedId {
            throw CaffeinateCryptoError.identityKeyMismatch
        }
        guard serverHello.serverIdentityPublicKey == expectedServerPublicKey else {
            throw CaffeinateCryptoError.identityKeyMismatch
        }
        guard serverHello.serverNonce.count == 32 else {
            throw CaffeinateCryptoError.invalidKeyData
        }

        let serverSignPub: Curve25519.Signing.PublicKey
        let serverEphemeralPub: Curve25519.KeyAgreement.PublicKey
        do {
            serverSignPub = try Curve25519.Signing.PublicKey(rawRepresentation: serverHello.serverIdentityPublicKey)
            serverEphemeralPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverHello.serverEphemeralPublicKey)
        } catch {
            throw CaffeinateCryptoError.invalidKeyData
        }

        let transcript = E2EEHandshakeCrypto.computeTranscriptDigest(
            clientHello: clientHello,
            serverId: serverHello.serverId,
            serverIdentityPublicKey: serverHello.serverIdentityPublicKey,
            serverEphemeralPublicKey: serverHello.serverEphemeralPublicKey,
            serverNonce: serverHello.serverNonce
        )

        guard serverSignPub.isValidSignature(serverHello.serverSignature, for: transcript) else {
            throw CaffeinateCryptoError.invalidSignature
        }

        let sharedSecret = try ephemeralPrivateKey.sharedSecretFromKeyAgreement(with: serverEphemeralPub)
        let keys = E2EEHandshakeCrypto.deriveSessionKeys(
            sharedSecret: sharedSecret,
            clientNonce: clientHello.clientNonce,
            serverNonce: serverHello.serverNonce,
            transcriptDigest: transcript
        )

        self.cipher = E2EERecordCipher(
            sendKey: keys.clientToServer,
            receiveKey: keys.serverToClient,
            transcriptBinding: transcript
        )
        self.verifiedServerPeer = PairedPeer(
            id: serverHello.serverId,
            name: serverHello.serverName,
            identityPublicKey: serverHello.serverIdentityPublicKey,
            pairedAt: Date(),
            lastSeenAt: Date()
        )

        let clientAuthHash = E2EEHandshakeCrypto.clientAuthDigest(transcriptDigest: transcript)
        let clientSig = try localIdentity.signingPrivateKey.signature(for: clientAuthHash)
        return .clientAuth(ClientAuth(clientSignature: clientSig))
    }
}

/// Server-side E2EE handshake driver (Mac verifying iOS).
public final class ServerHandshakeMachine: @unchecked Sendable {
    private let localIdentity: DeviceIdentity
    private let serverName: String
    private let trustStore: TrustStore
    private let pairingProvider: @Sendable () -> ActivePairingSession?
    private let onPairingConsumed: @Sendable (PairedPeer) -> Void

    private let ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
    private let serverNonce = SecureRandom.bytes(count: 32)

    private var pendingClientHello: ClientHello?
    private var pendingTranscript: Data?
    private var pendingClientSigningKey: Curve25519.Signing.PublicKey?
    private var pendingCipher: E2EERecordCipher?
    private var isNewPairing = false

    public private(set) var authenticatedPeer: PairedPeer?
    public private(set) var cipher: E2EERecordCipher?

    public init(
        localIdentity: DeviceIdentity,
        serverName: String,
        trustStore: TrustStore,
        pairingProvider: @escaping @Sendable () -> ActivePairingSession?,
        onPairingConsumed: @escaping @Sendable (PairedPeer) -> Void
    ) {
        self.localIdentity = localIdentity
        self.serverName = serverName
        self.trustStore = trustStore
        self.pairingProvider = pairingProvider
        self.onPairingConsumed = onPairingConsumed
    }

    public func processClientHello(_ clientHello: ClientHello) throws -> HandshakeMessage {
        guard clientHello.protocolVersion == E2EEHandshakeCrypto.protocolVersion else {
            throw CaffeinateCryptoError.unsupportedProtocolVersion(clientHello.protocolVersion)
        }
        guard clientHello.clientNonce.count == 32 else {
            throw CaffeinateCryptoError.invalidKeyData
        }

        let clientSignPub: Curve25519.Signing.PublicKey
        let clientEphemeralPub: Curve25519.KeyAgreement.PublicKey
        do {
            clientSignPub = try Curve25519.Signing.PublicKey(rawRepresentation: clientHello.clientIdentityPublicKey)
            clientEphemeralPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientHello.clientEphemeralPublicKey)
        } catch {
            throw CaffeinateCryptoError.invalidKeyData
        }

        if let existing = trustStore.peer(id: clientHello.clientId) {
            guard existing.identityPublicKey == clientHello.clientIdentityPublicKey else {
                throw CaffeinateCryptoError.identityKeyMismatch
            }
            self.isNewPairing = false
        } else if let proof = clientHello.pairingProof {
            guard let session = pairingProvider() else {
                throw CaffeinateCryptoError.unauthorizedPeer
            }
            guard !session.isExpired else {
                throw CaffeinateCryptoError.pairingExpired
            }
            let valid = E2EEHandshakeCrypto.verifyPairingProof(
                proof,
                pairingSecret: session.secret,
                clientId: clientHello.clientId,
                clientIdentityPublicKey: clientHello.clientIdentityPublicKey,
                clientEphemeralPublicKey: clientHello.clientEphemeralPublicKey,
                clientNonce: clientHello.clientNonce
            )
            guard valid else {
                throw CaffeinateCryptoError.invalidPairingProof
            }
            self.isNewPairing = true
        } else {
            throw CaffeinateCryptoError.unauthorizedPeer
        }

        let serverEphemeralPubData = ephemeralPrivateKey.publicKey.rawRepresentation
        let transcript = E2EEHandshakeCrypto.computeTranscriptDigest(
            clientHello: clientHello,
            serverId: localIdentity.deviceId,
            serverIdentityPublicKey: localIdentity.publicKeyData,
            serverEphemeralPublicKey: serverEphemeralPubData,
            serverNonce: serverNonce
        )

        let serverSig = try localIdentity.signingPrivateKey.signature(for: transcript)
        let sharedSecret = try ephemeralPrivateKey.sharedSecretFromKeyAgreement(with: clientEphemeralPub)
        let keys = E2EEHandshakeCrypto.deriveSessionKeys(
            sharedSecret: sharedSecret,
            clientNonce: clientHello.clientNonce,
            serverNonce: serverNonce,
            transcriptDigest: transcript
        )

        self.pendingClientHello = clientHello
        self.pendingTranscript = transcript
        self.pendingClientSigningKey = clientSignPub
        self.pendingCipher = E2EERecordCipher(
            sendKey: keys.serverToClient,
            receiveKey: keys.clientToServer,
            transcriptBinding: transcript
        )

        return .serverHello(
            ServerHello(
                protocolVersion: E2EEHandshakeCrypto.protocolVersion,
                serverId: localIdentity.deviceId,
                serverName: serverName,
                serverIdentityPublicKey: localIdentity.publicKeyData,
                serverEphemeralPublicKey: serverEphemeralPubData,
                serverNonce: serverNonce,
                serverSignature: serverSig
            )
        )
    }

    public func processClientAuth(_ auth: ClientAuth) throws -> HandshakeMessage {
        guard let clientHello = pendingClientHello,
              let transcript = pendingTranscript,
              let clientSignPub = pendingClientSigningKey,
              let cipher = pendingCipher else {
            throw CaffeinateCryptoError.handshakeNotComplete
        }

        let authDigest = E2EEHandshakeCrypto.clientAuthDigest(transcriptDigest: transcript)
        guard clientSignPub.isValidSignature(auth.clientSignature, for: authDigest) else {
            throw CaffeinateCryptoError.invalidSignature
        }

        let peer = PairedPeer(
            id: clientHello.clientId,
            name: clientHello.clientName,
            identityPublicKey: clientHello.clientIdentityPublicKey,
            pairedAt: trustStore.peer(id: clientHello.clientId)?.pairedAt ?? Date(),
            lastSeenAt: Date()
        )
        try trustStore.recordAuthenticatedPeer(peer, pairing: isNewPairing)
        if isNewPairing {
            onPairingConsumed(peer)
        }

        self.authenticatedPeer = peer
        self.cipher = cipher
        return .serverReady(ServerReady(pairedNow: isNewPairing))
    }
}
