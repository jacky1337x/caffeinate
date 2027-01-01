import CryptoKit
import Foundation
import Network

public enum RelayError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration, offline, busy, unavailable, rejected, protocolViolation, invalidFrame

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: String(localized: "Check the relay URL, access token and route secret.", bundle: .module)
        case .offline: String(localized: "The Mac is not registered with this relay.", bundle: .module)
        case .busy: String(localized: "The relay route is already in use.", bundle: .module)
        case .unavailable: String(localized: "The relay is unavailable. Check the connection and try again.", bundle: .module)
        case .rejected: String(localized: "Relay access or server verification failed.", bundle: .module)
        case .protocolViolation: String(localized: "The relay returned an unexpected response.", bundle: .module)
        case .invalidFrame: String(localized: "The relayed message could not be verified.", bundle: .module)
        }
    }
}

/// A stable local identifier for an independently enabled relay registration.
/// Store the complete route in the device's secure storage.
public struct RelayRoute: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var configuration: RelayConfiguration
    public var enabled: Bool

    public init(id: UUID = UUID(), configuration: RelayConfiguration, enabled: Bool = true) {
        self.id = id
        self.configuration = configuration
        self.enabled = enabled
    }
}

/// Persist only in secure storage. Enrollment material is independent of
/// the per-phone encryption secret, which never leaves the two endpoints.
public struct RelayConfiguration: Codable, Sendable, Equatable, CustomStringConvertible {
    public static let hostedEndpoint = "wss://caff.o.ke/v1/relay"
    public var isHosted: Bool { endpointKey == Self.hostedEndpoint }

    /// A per-peer uniqueness key. Keep the actual URL intact for transport.
    public var endpointKey: String { Self.normalized(endpoint) }

    public static func endpointKey(for endpoint: String) -> String? {
        try? normalized(validateEndpoint(endpoint))
    }

    private static func normalized(_ url: URL) -> String {
        // The path and scheme are already fixed by validateEndpoint.
        let address = url.absoluteString.lowercased()
        guard url.scheme == "wss", url.port == 443 else { return address }
        return address.replacingOccurrences(of: ":443/v1/relay", with: "/v1/relay")
    }

    public let endpoint: URL
    /// Legacy and self-hosted access token. Automatic routes keep only an
    /// enrollment key on disk. Their short-lived Bearer lives in memory.
    public let token: String
    let enrollment: String?
    public var isAutomaticHosted: Bool { enrollment != nil }
    public let secret: String
    public var description: String { "RelayConfiguration(<redacted>)" }

    public static func generateSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { hex($0) }
    }

    public static func automaticHosted() -> Self {
        Self(automaticEndpoint: URL(string: hostedEndpoint)!,
             enrollment: generateSecret(), secret: generateSecret())
    }

    private init(automaticEndpoint: URL, enrollment: String, secret: String) {
        endpoint = automaticEndpoint
        token = ""
        self.enrollment = enrollment
        self.secret = secret
    }

    /// As with the other loopback initializer, this is never accepted from
    /// the wire, secure storage or the public API.
    func onTestRelay(port: UInt16) throws -> Self {
        guard let enrollment, port != 0, let url = URL(string: "ws://127.0.0.1:\(port)/v1/relay") else {
            throw RelayError.invalidConfiguration
        }
        return Self(automaticEndpoint: url, enrollment: enrollment, secret: secret)
    }

    private static func validateEndpoint(_ endpoint: String) throws -> URL {
        guard endpoint.utf8.count <= 512,
              let parts = URLComponents(string: endpoint, encodingInvalidCharacters: false),
              parts.scheme == "wss", let host = parts.host, Self.validHost(host),
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              endpoint == "wss://" + host + (parts.port.map { ":\($0)" } ?? "") + "/v1/relay",
              let url = parts.url else { throw RelayError.invalidConfiguration }
        return url
    }

    public init(endpoint: String, token: String, secret: String) throws {
        try self.init(validatedEndpoint: Self.validateEndpoint(endpoint), token: token, secret: secret)
    }

    /// Integration tests exercise the actual WebSocket stack on loopback.
    /// Neither the public initializer nor persisted configurations accept ws.
    init(loopbackPort: UInt16, token: String, secret: String) throws {
        guard loopbackPort != 0, let url = URL(string: "ws://127.0.0.1:\(loopbackPort)/v1/relay") else {
            throw RelayError.invalidConfiguration
        }
        try self.init(validatedEndpoint: url, token: token, secret: secret)
    }

    private init(validatedEndpoint: URL, token: String, secret: String) throws {
        guard (32...128).contains(token.utf8.count),
              token.utf8.allSatisfy({ Self.alphanumeric($0) || $0 == 45 || $0 == 95 }),
              token != secret, Self.bytes(secret, length: 32) != nil else {
            throw RelayError.invalidConfiguration
        }
        self.endpoint = validatedEndpoint
        self.token = token
        enrollment = nil
        self.secret = secret
    }

    private enum CodingKeys: String, CodingKey { case endpoint, token, enrollment, secret }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let endpoint = try fields.decode(String.self, forKey: .endpoint)
        let secret = try fields.decode(String.self, forKey: .secret)
        if fields.contains(.enrollment) {
            let key = try fields.decode(String.self, forKey: .enrollment)
            guard endpoint == Self.hostedEndpoint, !fields.contains(.token), key != secret,
                  Self.bytes(key, length: 32) != nil, Self.bytes(secret, length: 32) != nil else {
                throw RelayError.invalidConfiguration
            }
            self.init(automaticEndpoint: try Self.validateEndpoint(endpoint), enrollment: key, secret: secret)
        } else {
            try self.init(endpoint: endpoint, token: fields.decode(String.self, forKey: .token), secret: secret)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(endpoint.absoluteString, forKey: .endpoint)
        if let enrollment {
            try fields.encode(enrollment, forKey: .enrollment)
        } else {
            try fields.encode(token, forKey: .token)
        }
        try fields.encode(secret, forKey: .secret)
    }

    var watchIdentifier: String {
        let input = isAutomaticHosted
            ? Data(("caffeinate/watch/auto/v1" + route).utf8)
            : Data("caffeinate/watch/v1".utf8) + secretBytes
        return Self.hex(SHA256.hash(data: input))
    }

    var route: String {
        if let enrollment {
            return Self.hex(SHA256.hash(data: Self.bytes(enrollment, length: 32)!))
        }
        var hash = SHA256()
        hash.update(data: Data("caffeinate/relay/v1/route".utf8))
        hash.update(data: secretBytes)
        return Self.hex(hash.finalize())
    }

    var secretBytes: Data {
        // Invariant of both the public initializer and secure-storage decoder.
        Self.bytes(secret, length: 32)!
    }

    private static func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func validHost(_ host: String) -> Bool {
        if host.first == "[", host.last == "]" {
            return !host.contains("%") && IPv6Address(String(host.dropFirst().dropLast())) != nil
        }
        guard (1...253).contains(host.utf8.count) else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { alphanumeric($0) || $0 == 45 }
        }
    }

    private static func hex(_ data: some Sequence<UInt8>) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(_ hex: String, length: Int) -> Data? {
        guard hex.utf8.count == length * 2 else { return nil }
        var data = Data(capacity: length)
        var high: UInt8?
        for byte in hex.utf8 {
            let value: UInt8
            switch byte {
            case 48...57: value = byte - 48
            case 97...102: value = byte - 87
            default: return nil
            }
            if let first = high {
                data.append((first << 4) | value)
                high = nil
            } else {
                high = value
            }
        }
        return data
    }
}

extension RelayConfiguration {
    // This is a private, visually transferred credential, not a pairing URL.
    // The ID and key comparisons prevent accidental import on the wrong pair.
    // Base64 offers no confidentiality: never log this code or send it to a relay.
    private static let setupVersion = "CAFF-RELAY-1"

    private static func peerBinding(_ id: UUID, _ publicKey: Data) throws -> Data {
        guard publicKey.count == 32 else { throw RelayError.invalidConfiguration }
        return withUnsafeBytes(of: id.uuid) { Data($0) } + publicKey
    }

    private static func milliseconds(_ date: Date) throws -> UInt64 {
        guard let value = UInt64(exactly: (date.timeIntervalSince1970 * 1000).rounded(.down)) else {
            throw RelayError.invalidConfiguration
        }
        return value
    }

    /// Only display locally after direct pairing. The import window does not
    /// change the lifetime of the service token or the individual route secret.
    public func hostedSetupCode(mac: DeviceIdentity, phone: PairedPeer, now: Date = Date()) throws -> String {
        guard isHosted, !isAutomaticHosted else { throw RelayError.invalidConfiguration }
        var payload = try Self.peerBinding(mac.deviceId, mac.publicKeyData)
        payload += try Self.peerBinding(phone.id, phone.identityPublicKey)
        payload += secretBytes
        payload.append(contentsOf: token.utf8)
        return "\(Self.setupVersion).\(try Self.milliseconds(now)).\(payload.base64EncodedString())"
    }

    /// The chosen Mac must already be pinned locally. The code cannot select
    /// an arbitrary destination or cause a new identity to be trusted.
    public static func fromHostedSetupCode(_ code: String, mac: PairedPeer, phone: DeviceIdentity,
                                           now: Date = Date()) throws -> RelayConfiguration {
        guard code.utf8.count <= 384 else { throw RelayError.invalidConfiguration }
        let parts = code.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        let current = try milliseconds(now)
        guard parts.count == 3, parts[0] == setupVersion,
              let issued = UInt64(parts[1]), String(issued) == parts[1],
              issued <= current, current - issued < 300_000,
              let payload = Data(base64Encoded: String(parts[2])),
              payload.base64EncodedString() == parts[2] else {
            throw RelayError.invalidConfiguration
        }
        let binding = try peerBinding(mac.id, mac.identityPublicKey) + peerBinding(phone.deviceId, phone.publicKeyData)
        guard payload.starts(with: binding) else { throw RelayError.invalidConfiguration }
        let credentials = payload.dropFirst(binding.count)
        return try RelayConfiguration(endpoint: hostedEndpoint,
                                      token: String(decoding: credentials.dropFirst(32), as: UTF8.self),
                                      secret: hex(credentials.prefix(32)))
    }
}
