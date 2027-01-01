import Foundation

public struct ContactSubscription: Decodable, Sendable, Equatable {
    public let id: String
    public let active: Bool

    public init(id: String, active: Bool) {
        self.id = id
        self.active = active
    }
}

public enum ContactWatchError: LocalizedError, Sendable {
    case unsupported, unavailable, denied, invalid

    public var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "This relay does not offer contact alerts.", bundle: .module)
        case .unavailable: String(localized: "Could not reach the alert service. Try again.", bundle: .module)
        case .denied: String(localized: "Alert service access or certificate verification failed.", bundle: .module)
        case .invalid: String(localized: "Could not verify the alert subscription.", bundle: .module)
        }
    }
}

/// Only an explicit subscription sends a push token. The independent HTTPS
/// heartbeat contains no telemetry, pairing ID, route secret or device name.
public struct ContactWatch: Sendable {
    private let relay: RelayConfiguration

    private struct Message: Encodable {
        let version = 1
        let watch: String
        let action: String
        let id: String?
        let deviceToken: String?
    }

    private struct Reply: Decodable {
        let version: Int
        let subscription: ContactSubscription?

        private enum CodingKeys: CodingKey { case version, subscription }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            version = try fields.decode(Int.self, forKey: .version)
            // A missing field is malformed. Only an explicit null confirms removal.
            subscription = try fields.decode(ContactSubscription?.self, forKey: .subscription)
        }
    }

    public init(_ relay: RelayConfiguration) { self.relay = relay }

    public func inspect() async throws -> ContactSubscription? {
        try await post("inspect")
    }

    public func subscribe(id: String, deviceToken: String) async throws {
        guard try await post("subscribe", id, deviceToken) != nil else { throw ContactWatchError.invalid }
    }

    public func refresh(id: String, deviceToken: String) async throws -> Bool {
        try await post("refresh", id, deviceToken) != nil
    }

    public func beat(id: String) async throws -> Bool {
        try await post("beat", id)?.active == true
    }

    public func cancel(id: String) async throws {
        guard try await post("cancel", id) == nil else { throw ContactWatchError.invalid }
    }

    private func post(_ action: String, _ id: String? = nil, _ token: String? = nil) async throws -> ContactSubscription? {
        if let id, RelayConfiguration.bytes(id, length: 16) == nil { throw ContactWatchError.invalid }
        if let token {
            guard (2...1024).contains(token.utf8.count),
                  RelayConfiguration.bytes(token, length: token.utf8.count / 2) != nil else { throw ContactWatchError.invalid }
        }
        guard var parts = URLComponents(url: relay.endpoint, resolvingAgainstBaseURL: false) else {
            throw ContactWatchError.invalid
        }
        // Only the internal test initializer permits a cleartext loopback URL.
        parts.scheme = parts.scheme == "ws" ? "http" : "https"
        parts.path = "/v1/watch"
        guard let url = parts.url else { throw ContactWatchError.invalid }
        let identifier = relay.watchIdentifier
        let bearer: String
        do { bearer = try await HostedRelayAdmission.shared.bearer(for: relay) }
        catch RelayError.rejected { throw ContactWatchError.denied }
        catch { throw ContactWatchError.unavailable }
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Message(watch: identifier, action: action, id: id, deviceToken: token))
        let options = URLSessionConfiguration.ephemeral
        options.timeoutIntervalForResource = 10
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.urlCache = nil
        let session = URLSession(configuration: options, delegate: RelayDelegate { _ in }, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url else { throw ContactWatchError.denied }
            switch http.statusCode {
            case 200: break
            case 401 where relay.isAutomaticHosted:
                await HostedRelayAdmission.shared.invalidate(relay, bearer: bearer)
                throw ContactWatchError.unavailable
            case 300...399, 401, 403: throw ContactWatchError.denied
            case 400, 404, 405, 501: throw ContactWatchError.unsupported
            default: throw ContactWatchError.unavailable
            }
            var data = Data()
            for try await byte in stream {
                guard data.count < 1024 else { throw ContactWatchError.invalid }
                data.append(byte)
            }
            guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.version == 1 else {
                throw ContactWatchError.invalid
            }
            if let result = reply.subscription {
                guard RelayConfiguration.bytes(result.id, length: 16) != nil,
                      id == nil || id == result.id else { throw ContactWatchError.invalid }
            }
            return reply.subscription
        } catch let error as ContactWatchError {
            throw error
        } catch let error as URLError where RelayDelegate.isRejection(error.code) {
            throw ContactWatchError.denied
        } catch {
            throw ContactWatchError.unavailable
        }
    }
}
