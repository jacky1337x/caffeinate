import Foundation
import Observation

@MainActor
protocol ServiceChannel: AnyObject {
    func send(_ data: Data, timeout: Duration) async throws -> Data
    func invalidate()
}
extension SessionConnection: ServiceChannel {}

/// Holds no system resources. Automatic refresh only ever reads an existing
/// session. A failed operation is never queued for the next connection.
@MainActor @Observable
final class ServiceClient {
    private let selection: UUID
    private let makeChannel: () throws -> any ServiceChannel
    @ObservationIgnored private var channel: (any ServiceChannel)?
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored var onDisconnect: (() -> Void)?
    private var session: UUID?
    private(set) var snapshot: ServiceSnapshot?
    private(set) var problem: String?
    private(set) var busy = false
    private(set) var inactive = false
    var connected: Bool { session != nil }

    init(selection: UUID, makeChannel: @escaping () throws -> any ServiceChannel = { try SessionConnection() }) {
        self.selection = selection
        self.makeChannel = makeChannel
    }

    func reconnect() { Task { await connect(startIfNeeded: false) } }
    func start() { Task { await connect(startIfNeeded: true) } }
    func send(_ command: ServiceCommand) { Task { await perform(command) } }

    func connect(startIfNeeded: Bool) async {
        guard !busy, !connected else { return }
        busy = true
        defer { busy = false }
        generation += 1
        problem = nil
        do {
            channel = try makeChannel()
            // Only a new launch or the explicit Start button may create
            // resources. Reconnection after a lost quit reply is read-only.
            let action: ServiceRequest.Action = startIfNeeded ? .attach(selection) : .resume(selection)
            let response = try await exchange(action, timeout: .seconds(60))
            if case .inactive = response {
                detach()
                inactive = true
                return
            }
            try accept(response)
        } catch {
            lostConnection(changing: false)
        }
    }

    func refresh() async {
        guard let session, !busy, !polling else { return }
        polling = true
        defer { polling = false }
        let before = generation
        do {
            let response = try await exchange(.status(session))
            // A poll that was in flight when the user clicked must never
            // overwrite the newer action reply, including a failed quit.
            guard before == generation else { return }
            try accept(response, preserveProblem: true)
        } catch {
            if before == generation { lostConnection(changing: false) }
        }
    }

    func perform(_ command: ServiceCommand) async {
        guard let session, !busy else { return }
        busy = true
        defer { busy = false }
        generation += 1
        do {
            let response = try await exchange(.perform(session, command))
            try accept(response)
        } catch {
            lostConnection(changing: true)
        }
    }

    func quit() async -> Bool {
        guard let session, !busy else { return false }
        busy = true
        defer { busy = false }
        generation += 1
        do {
            let response = try await exchange(.quit(session), timeout: .seconds(120))
            if case .stopped = response {
                detach()
                return true
            }
            try accept(response)
        } catch {
            lostConnection(changing: true)
        }
        return false
    }

    func endSession(_ service: ServiceRegistration, unregister: Bool,
                    reserve: () throws -> SessionLease = { try SessionLease.acquire(markRunning: false) }) async -> Bool {
        guard !busy, !service.changing else { return false }
        let disconnected = !connected
        if connected {
            guard await quit() else { return false }
            if !unregister { return true }
        }
        busy = true
        defer { busy = false }
        // Do not unregister an owner that is still restoring sleep or a new
        // session that another UI started after our quit acknowledgement.
        guard let lease = try? reserve() else {
            problem = String(localized: "Another session may still be running. Reconnect and try again.")
            return false
        }
        if disconnected, !(await service.finishAbandonedSession(whileHolding: lease)) {
            problem = String(localized: "Sleep settings still need to be restored. Retry before quitting.")
            return false
        }
        inactive = true
        problem = nil
        return !unregister ? true : await service.setEnabled(false, whileHolding: lease)
    }

    func detach() {
        generation += 1
        session = nil
        channel?.invalidate()
        channel = nil
    }

    private func exchange(_ action: ServiceRequest.Action, timeout: Duration = .seconds(5)) async throws -> ServiceReply {
        guard let channel else { throw SessionTransportError.disconnected }
        let data = try JSONEncoder().encode(ServiceRequest(action: action))
        let response = try await channel.send(data, timeout: timeout)
        guard self.channel === channel else { throw SessionTransportError.disconnected }
        return try JSONDecoder().decode(ServiceReply.self, from: response)
    }

    private func accept(_ response: ServiceReply, preserveProblem: Bool = false) throws {
        guard case .current(let id, let snapshot, let message) = response,
              session == nil || id == session else { throw SessionTransportError.disconnected }
        inactive = false
        session = id
        self.snapshot = snapshot
        if !preserveProblem { problem = message }
    }

    private func lostConnection(changing: Bool) {
        detach()
        inactive = false
        problem = changing
            ? String(localized: "No reply. The result is unknown. Reconnect to check before trying again.")
            : String(localized: "Can’t reach the service. Check Login Items or disable the service to use the full dashboard.")
        onDisconnect?()
    }
}
