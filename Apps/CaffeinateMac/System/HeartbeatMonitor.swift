import CaffeinateCore
import Foundation
import Observation

protocol HeartbeatService: Sendable {
    func inspect() async throws -> ContactSubscription?
    func beat(id: String) async throws -> Bool
    func cancel(id: String) async throws
}

extension ContactWatch: HeartbeatService {}

/// Each device has its own consent and subscription. The HTTP timer runs
/// independently of local TCP, connected phones and WebSocket registration.
@MainActor @Observable
final class HeartbeatMonitor {
    enum Phase: Equatable {
        case checking, active, retrying, stopped(String)

        var enabled: Bool {
            if case .stopped = self { return false }
            return true
        }
    }

    private final class Session {
        let peer: PairedPeer
        let route: RelayRoute
        let service: any HeartbeatService
        var subscription: String?
        var task: Task<Void, Never>?

        init(_ peer: PairedPeer, route: RelayRoute, id: String?, service: any HeartbeatService) {
            self.peer = peer
            self.route = route
            self.subscription = id
            self.service = service
        }
    }

    private let profiles: RelayProfiles
    private let service: (RelayConfiguration) -> any HeartbeatService
    private let interval: Duration
    @ObservationIgnored private var sessions: [UUID: Session] = [:]
    private(set) var states: [UUID: Phase] = [:]
    private(set) var routeIDs: [UUID: UUID] = [:]
    var warning: String?

    init(profiles: RelayProfiles, interval: Duration = .seconds(60),
         service: @escaping (RelayConfiguration) -> any HeartbeatService = { ContactWatch($0) }) {
        self.profiles = profiles
        self.interval = interval
        self.service = service
    }

    func start(_ peer: PairedPeer, relay: RelayConfiguration, restoring id: String? = nil) {
        guard let entry = try? profiles.entry(peer),
              let route = entry.routes.first(where: { $0.configuration == relay }) else { return }
        start(peer, route: route, in: entry, restoring: id)
    }

    func start(_ peer: PairedPeer, route: RelayRoute, in entry: RelayProfiles.Entry, restoring id: String? = nil) {
        let key = peer.id
        guard sessions[key] == nil, route.enabled, !route.configuration.isHosted,
              entry.publicKey == peer.identityPublicKey, entry.routes.contains(route),
              entry.heartbeat?.id == id, entry.heartbeat == nil || entry.heartbeat?.routeID == route.id else { return }
        let session = Session(peer, route: route, id: id, service: service(route.configuration))
        sessions[key] = session
        routeIDs[key] = route.id
        states[key] = .checking
        session.task = Task { [weak self, weak session, interval] in
            while !Task.isCancelled {
                guard await self?.send(session) == true else { return }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func send(_ session: Session?) async -> Bool {
        guard let session else { return false }
        let key = session.peer.id
        guard sessions[key] === session else { return false }
        do {
            if session.subscription == nil {
                let remote = try await session.service.inspect()
                guard sessions[key] === session else { return false }
                guard let remote else { return expired(session) }
                // Keep the exact subscription ID. A replacement on the phone
                // always requires a new opt-in on this Mac.
                try profiles.updateHeartbeat(remote.id, route: session.route, peer: session.peer)
                session.subscription = remote.id
            }
            guard let id = session.subscription else { return false }
            let accepted = try await session.service.beat(id: id)
            guard sessions[key] === session else { return false }
            guard accepted else { return expired(session) }
            states[key] = .active
            return true
        } catch {
            guard sessions[key] === session else { return false }
            if session.subscription != nil, error as? ContactWatchError == .unavailable {
                states[key] = .retrying
                return true
            }
            stop(key, cancelRemote: false)
            routeIDs[key] = session.route.id
            states[key] = .stopped(error.localizedDescription)
            return false
        }
    }

    private func expired(_ session: Session) -> Bool {
        stop(session.peer.id, cancelRemote: false)
        routeIDs[session.peer.id] = session.route.id
        states[session.peer.id] = .stopped(String(localized: "Enable lost contact alerts on this iPhone first."))
        return false
    }

    func stop(_ key: UUID, clearSaved: Bool = true, cancelRemote: Bool = true) {
        states[key] = nil
        routeIDs[key] = nil
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.task?.cancel()
        guard let id = session.subscription else { return }
        if clearSaved {
            do { try profiles.updateHeartbeat(nil, route: session.route, peer: session.peer) }
            catch { warning = String(localized: "Couldn’t save the heartbeat setting. Check Keychain before restarting.") }
        }
        guard cancelRemote else { return }
        Task { [weak self] in
            do { try await session.service.cancel(id: id) }
            catch {
                self?.warning = String(localized: "Heartbeats stopped locally. The relay may still send one alert. Check the subscription on your iPhone.")
            }
        }
    }

    /// Quitting makes the Mac unreachable. Keep consent for the next launch.
    func shutdown() {
        for session in sessions.values { session.task?.cancel() }
        sessions.removeAll()
        states.removeAll()
        routeIDs.removeAll()
    }
}
