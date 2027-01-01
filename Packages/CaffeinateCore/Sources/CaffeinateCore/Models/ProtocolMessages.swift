import Foundation

// MARK: - Remote Control Protocol

/// Commands sent from an authenticated iOS client to the macOS host over E2EE.
public enum RemoteCommand: Codable, Equatable, Sendable {
    case getStatus
    case setAwake(mode: AwakeMode, duration: AwakeDuration?, strategy: ClamshellStrategy?)
    case lockScreen
    case setAutoRevertOnBattery(Bool)
    /// Select an existing profile by stable ID. The Mac checks both the
    /// advertised revision and its current safety policy before acting.
    case setWorkDisplay(id: UUID, mounted: Bool, revision: UUID)
    case ping(nonce: UInt64)
}

/// Application-layer messages transmitted exclusively inside ChaCha20-Poly1305 encrypted records.
public enum WireMessage: Codable, Equatable, Sendable {
    case command(requestId: UUID, command: RemoteCommand)
    // Older v1 decoders ignore the extra key inside this existing case. Only
    // a direct getStatus reply can advertise the new, private exchange.
    case commandResult(requestId: UUID, ok: Bool, message: String?, snapshot: MacPowerSnapshot,
                       hostedRelayVersion: Int? = nil)
    case hostedRelayRequest(requestId: UUID)
    case hostedRelayResult(requestId: UUID, configuration: RelayConfiguration?)
    case statusUpdate(MacPowerSnapshot)
    case pong(nonce: UInt64, serverTime: Date)
    case error(code: String, message: String)
}

// MARK: - Handshake Messages (Unencrypted Envelope -> Cryptographically Authenticated)

public enum HandshakeMessage: Codable, Equatable, Sendable {
    case clientHello(ClientHello)
    case serverHello(ServerHello)
    case clientAuth(ClientAuth)
    case serverReady(ServerReady)
    case rejected(HandshakeRejection)
}

public struct ClientHello: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let clientId: UUID
    public let clientName: String
    /// Raw 32-byte Ed25519 public key.
    public let clientIdentityPublicKey: Data
    /// Raw 32-byte X25519 ephemeral public key.
    public let clientEphemeralPublicKey: Data
    /// 32-byte CSPRNG nonce.
    public let clientNonce: Data
    /// Present only during first-time pairing: HMAC-SHA256 using one-time pairing secret.
    public let pairingProof: Data?

    public init(
        protocolVersion: Int = 1,
        clientId: UUID,
        clientName: String,
        clientIdentityPublicKey: Data,
        clientEphemeralPublicKey: Data,
        clientNonce: Data,
        pairingProof: Data?
    ) {
        self.protocolVersion = protocolVersion
        self.clientId = clientId
        self.clientName = clientName
        self.clientIdentityPublicKey = clientIdentityPublicKey
        self.clientEphemeralPublicKey = clientEphemeralPublicKey
        self.clientNonce = clientNonce
        self.pairingProof = pairingProof
    }
}

public struct ServerHello: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let serverId: UUID
    public let serverName: String
    /// Raw 32-byte Ed25519 public key.
    public let serverIdentityPublicKey: Data
    /// Raw 32-byte X25519 ephemeral public key.
    public let serverEphemeralPublicKey: Data
    /// 32-byte CSPRNG nonce.
    public let serverNonce: Data
    /// Ed25519 signature by serverIdentityPrivateKey over handshake transcript digest.
    public let serverSignature: Data

    public init(
        protocolVersion: Int = 1,
        serverId: UUID,
        serverName: String,
        serverIdentityPublicKey: Data,
        serverEphemeralPublicKey: Data,
        serverNonce: Data,
        serverSignature: Data
    ) {
        self.protocolVersion = protocolVersion
        self.serverId = serverId
        self.serverName = serverName
        self.serverIdentityPublicKey = serverIdentityPublicKey
        self.serverEphemeralPublicKey = serverEphemeralPublicKey
        self.serverNonce = serverNonce
        self.serverSignature = serverSignature
    }
}

public struct ClientAuth: Codable, Equatable, Sendable {
    /// Ed25519 signature by clientIdentityPrivateKey over SHA256(transcript || "client-auth").
    public let clientSignature: Data

    public init(clientSignature: Data) {
        self.clientSignature = clientSignature
    }
}

public struct ServerReady: Codable, Equatable, Sendable {
    public let pairedNow: Bool

    public init(pairedNow: Bool) {
        self.pairedNow = pairedNow
    }
}

public struct HandshakeRejection: Codable, Equatable, Sendable {
    public let code: String
    public let reason: String

    public init(code: String, reason: String) {
        self.code = code
        self.reason = reason
    }
}

// MARK: - Out-of-Band QR Pairing Payload

/// Compact payload encoded inside a QR code or copyable pairing URI (`caffeinate://pair?...`).
public struct PairingPayload: Codable, Equatable, Sendable {
    public let version: Int
    public let serverId: UUID
    public let serverName: String
    /// Raw 32-byte Ed25519 identity public key of the Mac (pinned by iOS against MITM).
    public let serverIdentityPublicKey: Data
    /// 32-byte one-time pairing secret generated by the Mac.
    public let pairingSecret: Data
    /// Optional LAN IPv4 / hostname hint for direct fallback when mDNS is unavailable.
    public let hostHint: String?
    /// Listening TCP port hint.
    public let portHint: UInt16?
    public let expiresAt: Date

    public init(
        version: Int = 1,
        serverId: UUID,
        serverName: String,
        serverIdentityPublicKey: Data,
        pairingSecret: Data,
        hostHint: String?,
        portHint: UInt16?,
        expiresAt: Date
    ) {
        self.version = version
        self.serverId = serverId
        self.serverName = serverName
        self.serverIdentityPublicKey = serverIdentityPublicKey
        self.pairingSecret = pairingSecret
        self.hostHint = hostHint
        self.portHint = portHint
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        Date() >= expiresAt
    }

    public var fingerprint: String {
        KeyFingerprint.format(publicKeyData: serverIdentityPublicKey)
    }

    /// Encodes payload as a compact URL string suitable for QR code generation or manual copy/paste.
    public func toURIString() throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let jsonData = try encoder.encode(self)
        let b64 = jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "caffeinate://pair?v=\(version)&p=\(b64)"
    }

    /// Parses either a `caffeinate://pair?...` URI or raw base64url payload string.
    public static func parse(from raw: String) throws -> PairingPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded: String
        if let components = URLComponents(string: trimmed),
           components.scheme?.lowercased() == "caffeinate",
           let payloadParam = components.queryItems?.first(where: { $0.name == "p" })?.value {
            encoded = payloadParam
        } else {
            encoded = trimmed
        }

        var standardB64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standardB64.count % 4
        if remainder > 0 {
            standardB64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let data = Data(base64Encoded: standardB64) else {
            throw CaffeinateCryptoError.invalidPairingPayload
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let payload = try decoder.decode(PairingPayload.self, from: data)
        guard payload.version == 1,
              payload.serverIdentityPublicKey.count == 32,
              payload.pairingSecret.count == 32 else {
            throw CaffeinateCryptoError.invalidPairingPayload
        }
        return payload
    }
}
