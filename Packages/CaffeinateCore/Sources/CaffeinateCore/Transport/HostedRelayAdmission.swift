import Foundation

/// Each end can renew independently, including after pairing entirely offline.
/// Keep only short-lived authorizations in memory, scoped to the issuer and
/// the public route. Never cache the enrollment key or the encryption secret.
actor HostedRelayAdmission {
    static let shared = HostedRelayAdmission()

    private struct Ticket {
        let bearer: String
        let renewAt: ContinuousClock.Instant
    }

    private struct Reply: Decodable {
        let version: Int
        let token: String
        let expiresIn: Int
    }

    private var tickets: [String: Ticket] = [:]
    private var pending: [String: Task<Ticket, any Error>] = [:]

    func bearer(for relay: RelayConfiguration) async throws -> String {
        guard let enrollment = relay.enrollment else { return relay.token }
        let key = relay.endpointKey + "/" + relay.route
        tickets = tickets.filter { $0.value.renewAt > .now }
        if let ticket = tickets[key] { return ticket.bearer }
        if let task = pending[key] { return try await task.value.bearer }
        let task = Task {
            try await Self.issue(endpoint: relay.endpoint, enrollment: enrollment, route: relay.route)
        }
        pending[key] = task
        defer { pending[key] = nil }
        let ticket = try await task.value
        tickets[key] = ticket
        return ticket.bearer
    }

    func invalidate(_ relay: RelayConfiguration, bearer: String) {
        let key = relay.endpointKey + "/" + relay.route
        if tickets[key]?.bearer == bearer { tickets[key] = nil }
    }

    private static func issue(endpoint: URL, enrollment: String, route: String) async throws -> Ticket {
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw RelayError.invalidConfiguration
        }
        // Only the internal loopback initializer permits HTTP.
        parts.scheme = parts.scheme == "ws" ? "http" : "https"
        parts.path = "/v1/issue"
        guard let url = parts.url else { throw RelayError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Enrollment " + enrollment, forHTTPHeaderField: "Authorization")
        let options = URLSessionConfiguration.ephemeral
        options.timeoutIntervalForResource = 6
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.urlCache = nil
        let session = URLSession(configuration: options, delegate: RelayDelegate { _ in }, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let start = ContinuousClock.now
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url else { throw RelayError.rejected }
            switch http.statusCode {
            case 200: break
            case 300...399, 401, 403: throw RelayError.rejected
            default: throw RelayError.unavailable
            }
            var data = Data()
            for try await byte in stream {
                guard data.count < 1024 else { throw RelayError.protocolViolation }
                data.append(byte)
            }
            guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
                  reply.version == 1, (120...3600).contains(reply.expiresIn),
                  reply.token.hasPrefix("a1_" + route + "_"), reply.token.utf8.count == 122,
                  reply.token.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw RelayError.protocolViolation
            }
            return Ticket(bearer: reply.token, renewAt: start.advanced(by: .seconds(reply.expiresIn - 60)))
        } catch let error as RelayError {
            throw error
        } catch let error as URLError where RelayDelegate.isRejection(error.code) {
            throw RelayError.rejected
        } catch {
            throw RelayError.unavailable
        }
    }
}
