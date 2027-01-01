import CaffeinateCore
import CryptoKit
import Foundation
import Observation

protocol ContactAlertService: Sendable {
    func inspect() async throws -> ContactSubscription?
    func subscribe(id: String, deviceToken: String) async throws
    func refresh(id: String, deviceToken: String) async throws -> Bool
    func cancel(id: String) async throws
}

extension ContactWatch: ContactAlertService {}

enum PushIssue: LocalizedError {
    case permission, registration, timeout, expired

    var errorDescription: String? {
        switch self {
        case .permission:
            String(localized: "Allow notifications for Caffeinate in iPhone Settings, then try again.")
        case .registration, .timeout:
            String(localized: "Couldn’t register for push notifications. Check the connection and the app’s push capability.")
        case .expired:
            String(localized: "This alert subscription is no longer available. Enable alerts again to start a new one.")
        }
    }
}

/// Only an explicit tap can create a subscription. APNs token rotation can
/// update a matching subscription, never create one on a replacement route.
@MainActor @Observable
final class ContactAlerts {
    enum Status { case subscribed, waiting, active }
    private struct Entry: Codable {
        let id: String
        let pin: Data
        let binding: Data

        static func digest(_ relay: RelayConfiguration) throws -> Data {
            if relay.isAutomaticHosted {
                // Bind consent to the saved enrollment as well as the route
                // secret. A short-lived access token is never part of it.
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                return Data(SHA256.hash(data: try encoder.encode(relay)))
            }
            // Keep existing self-hosted and legacy subscriptions valid.
            let fields = [relay.endpoint.absoluteString, relay.token, relay.secret]
            return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
        }
    }
    private struct Subscription {
        let relay: RelayConfiguration
        let id: String
        var status: Status
    }

    private let trust: TrustStore
    private let routes: RemoteRouteStore
    private let diagnostics: PhoneDiagnostics?
    private let service: (RelayConfiguration) -> any ContactAlertService
    private var subscriptions: [UUID: Subscription] = [:]
    private var operations: [UUID: UUID] = [:]
    private(set) var issues: [UUID: String] = [:]
    var cleanupWarning: String?
    @ObservationIgnored private var tokenProvider: ((_ requestPermission: Bool) async throws -> String)?
    @ObservationIgnored private var refreshed: [UUID: Data] = [:]
    @ObservationIgnored private var pendingTokens: [UUID: String] = [:]

    init(trust: TrustStore, routes: RemoteRouteStore, diagnostics: PhoneDiagnostics? = nil,
         service: @escaping (RelayConfiguration) -> any ContactAlertService = { ContactWatch($0) }) {
        self.trust = trust
        self.routes = routes
        self.diagnostics = diagnostics
        self.service = service
        for peer in trust.allPeers() {
            do {
                guard let data = try routes.storage.loadData(for: key(peer)) else { continue }
                let entry = try JSONDecoder().decode(Entry.self, from: data)
                let saved = try routes.load(peer)
                // A priority change must never move APNs consent to a different operator.
                guard entry.pin == peer.identityPublicKey,
                      let relay = try saved.relays.first(where: {
                          guard $0.enabled else { return false }
                          return entry.binding == (try Entry.digest($0.configuration))
                      })?.configuration,
                      saved.mode == .automatic || saved.mode == .relay else {
                    try routes.storage.deleteData(for: key(peer))
                    continue
                }
                subscriptions[peer.id] = Subscription(relay: relay, id: entry.id, status: .subscribed)
            } catch {
                diagnostics?.record(.subscription, .failed, reason: .storage)
                issues[peer.id] = RemoteRouteError.storage.localizedDescription
            }
        }
    }

    private func key(_ peer: PairedPeer) -> String { "caffeinate.alert.v1." + peer.id.uuidString }
    func status(_ peer: PairedPeer) -> Status? { subscriptions[peer.id]?.status }
    func subscriptionEndpoint(_ peer: PairedPeer) -> String? {
        subscriptions[peer.id]?.relay.endpoint.absoluteString
    }
    func busy(_ peer: PairedPeer) -> Bool { operations[peer.id] != nil }

    /// Called once at launch. A new installation never prompts or registers here.
    func start(using provider: @escaping (_ requestPermission: Bool) async throws -> String) async {
        guard tokenProvider == nil else { return }
        tokenProvider = provider
        guard !subscriptions.isEmpty else { return }
        do {
            let token = try await provider(false)
            diagnostics?.record(.notifications, .succeeded)
            await refresh(token: token)
        } catch {
            diagnostics?.record(.notifications, .failed, reason: reason(for: error))
            for id in subscriptions.keys { issues[id] = error.localizedDescription }
        }
    }

    func refresh(token: String) async {
        // Coalesce simultaneous delegate callbacks. A token rotated while
        // checking a subscription must supersede an older in-flight refresh.
        let peers = trust.allPeers().filter { subscriptions[$0.id] != nil }
        for peer in peers { pendingTokens[peer.id] = token }
        for peer in peers { await refreshIfNeeded(peer) }
    }

    private func refreshIfNeeded(_ peer: PairedPeer) async {
        guard !busy(peer), let token = pendingTokens.removeValue(forKey: peer.id) else { return }
        let digest = Data(SHA256.hash(data: Data(token.utf8)))
        guard refreshed[peer.id] != digest else { return }
        await update(peer, action: .rotate(token, digest))
    }

    enum Action {
        case enable(endpoint: String)
        case check, disable
        case rotate(String, Data)
    }

    // Neither the service errors nor the Action values (which carry credentials)
    // may be serialized into a diagnostic report.
    private func reason(for error: any Error) -> PhoneDiagnostics.Reason {
        switch error {
        case PushIssue.permission, ContactWatchError.denied: .denied
        case PushIssue.timeout: .timeout
        case PushIssue.expired: .expired
        case ContactWatchError.unsupported: .unsupported
        case ContactWatchError.unavailable: .transport
        case ContactWatchError.invalid, RelayError.protocolViolation: .protocolError
        case RemoteRouteError.storage: .storage
        case RemoteRouteError.identity: .identity
        case RemoteRouteError.unavailable: .offline
        default: .other
        }
    }

    func update(_ peer: PairedPeer, action: Action) async {
        let key = peer.id
        guard !busy(peer), trust.peer(id: key)?.identityPublicKey == peer.identityPublicKey else { return }
        let ticket = UUID()
        operations[key] = ticket
        issues[key] = nil
        defer {
            if operations[key] == ticket {
                operations[key] = nil
                if pendingTokens[key] != nil { Task { await refreshIfNeeded(peer) } }
            }
        }
        var registering = false
        do {
            let saved = try routes.load(peer)
            guard let relay = saved.relayForAlerts(endpoint: subscriptionEndpoint(peer)) else {
                throw RemoteRouteError.unavailable
            }
            let watch = service(relay)
            switch action {
            case .enable(let endpoint):
                guard subscriptions[key] == nil, endpoint == relay.endpoint.absoluteString else { return }
                guard let tokenProvider else { throw PushIssue.registration }
                // Check support before asking for authorization or sending a token.
                _ = try await watch.inspect()
                guard operations[key] == ticket else { return }
                registering = true
                let token = try await tokenProvider(true)
                registering = false
                diagnostics?.record(.notifications, .succeeded)
                guard operations[key] == ticket, trust.peer(id: key)?.identityPublicKey == peer.identityPublicKey,
                      try routes.load(peer).alertRelay == relay else { return }
                let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                do { try await watch.subscribe(id: id, deviceToken: token) }
                catch {
                    // A lost acknowledgement may have left a pending registration.
                    await cancelRemote(watch, id: id)
                    throw error
                }
                guard operations[key] == ticket else {
                    await cancelRemote(watch, id: id)
                    return
                }
                do {
                    let entry = Entry(id: id, pin: peer.identityPublicKey, binding: try Entry.digest(relay))
                    try routes.storage.saveData(JSONEncoder().encode(entry), for: self.key(peer))
                } catch {
                    await cancelRemote(watch, id: id)
                    throw RemoteRouteError.storage
                }
                refreshed[key] = Data(SHA256.hash(data: Data(token.utf8)))
                subscriptions[key] = Subscription(relay: relay, id: id, status: .waiting)
                diagnostics?.record(.subscription, .pending, route: .relay)
                await refresh(token: token)

            case .disable:
                guard let current = subscriptions[key], current.relay == relay else { return }
                try await watch.cancel(id: current.id)
                guard operations[key] == ticket else { return }
                try forget(peer)
                diagnostics?.record(.subscription, .cancelled, route: .relay)
            case .check:
                guard let current = subscriptions[key], current.relay == relay else { return }
                let remote = try await watch.inspect()
                guard operations[key] == ticket else { return }
                guard let remote, remote.id == current.id else {
                    try forget(peer)
                    throw PushIssue.expired
                }
                subscriptions[key]?.status = remote.active ? .active : .waiting
                diagnostics?.record(.subscription, remote.active ? .succeeded : .pending, route: .relay)
            case .rotate(let token, let digest):
                guard let current = subscriptions[key], current.relay == relay else { return }
                let valid = try await watch.refresh(id: current.id, deviceToken: token)
                guard operations[key] == ticket else { return }
                guard valid else {
                    try forget(peer)
                    throw PushIssue.expired
                }
                refreshed[key] = digest
                diagnostics?.record(.subscription, .changed, route: .relay)
            }
        } catch {
            guard operations[key] == ticket else { return }
            if registering || error as? PushIssue == .registration {
                diagnostics?.record(.notifications, .failed, reason: reason(for: error))
            } else {
                diagnostics?.record(.subscription, .failed, route: .relay, reason: reason(for: error))
            }
            issues[key] = error.localizedDescription
        }
    }

    /// Invalidate queued callbacks synchronously before the next route can be used.
    /// An old subscription may be cancelled only at its original destination.
    func routeChanged(_ peer: PairedPeer, to relay: RelayConfiguration?) {
        if let existing = subscriptions[peer.id], existing.relay == relay { return }
        operations[peer.id] = nil
        issues[peer.id] = nil
        guard let old = subscriptions[peer.id] else { return }
        do { try forget(peer) }
        catch {
            diagnostics?.record(.subscription, .failed, reason: .storage)
            cleanupWarning = error.localizedDescription
        }
        Task { await cancelRemote(service(old.relay), id: old.id) }
    }

    private func forget(_ peer: PairedPeer) throws {
        subscriptions[peer.id] = nil
        refreshed[peer.id] = nil
        pendingTokens[peer.id] = nil
        do { try routes.storage.deleteData(for: key(peer)) }
        catch { throw RemoteRouteError.storage }
    }

    private func cancelRemote(_ watch: any ContactAlertService, id: String) async {
        do { try await watch.cancel(id: id) }
        catch {
            diagnostics?.record(.subscription, .unknown, route: .relay, reason: reason(for: error))
            cleanupWarning = String(localized: "Couldn’t confirm removal at the previous relay. Stop heartbeat alerts on your Mac.")
        }
    }
}
