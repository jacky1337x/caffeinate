import AppKit
import CaffeinateCore

/// The UI receives only the information it displays. No credentials, pairing
/// payloads, remote commands, arbitrary file access or administrator strategies.
struct ServiceSnapshot: Codable, Sendable {
    let status: LocalStatus
    let workDisplays: [WorkDisplayStatus]
    let displayRevision: UUID
    let paired: Int
    let connected: Int
    let listeningPort: UInt16?
    let keepDisplayAwake: Bool
    let warning: String?
    let canRestoreSystemSleep: Bool
}

enum ServiceCommand: Codable, Sendable {
    case mode(AwakeMode, AwakeDuration?)
    case cancelTimer, lock, restoreSleep, reload, retryRevocations
    case displayAwake(Bool)
    case strategy(ClamshellStrategy)
    case workDisplay(UUID, Bool, UUID)
}

struct ServiceRequest: Codable, Sendable {
    enum Action: Codable, Sendable {
        case attach(UUID)
        case resume(UUID)
        case status(UUID)
        case perform(UUID, ServiceCommand)
        case quit(UUID)
    }
    var version = 1
    let action: Action
}

enum ServiceReply: Codable, Sendable {
    case current(UUID, ServiceSnapshot, problem: String?)
    case unavailable
    case inactive
    case stopped
}

/// The LaunchAgent is demand-launched. Even an authenticated connection, a
/// status query or an old command must not start a fresh power session.
@MainActor
final class ServiceSession {
    private let create: (UUID) throws -> SessionRuntime
    private var runtime: SessionRuntime?
    private let id = UUID()
    private var registration: UUID?
    private(set) var ending = false
    private(set) var finished = false
    var idle: Bool { runtime == nil && !ending }

    init(create: @escaping (UUID) throws -> SessionRuntime) { self.create = create }

    func handle(_ bytes: Data) async -> Data {
        let reply: ServiceReply
        if bytes.count <= SessionPeer.requestLimit, let request = try? JSONDecoder().decode(ServiceRequest.self, from: bytes),
           request.version == 1, !ending {
            reply = await respond(to: request.action)
        } else {
            reply = .unavailable
        }
        return (try? JSONEncoder().encode(reply)) ?? Data()
    }

    private func respond(to action: ServiceRequest.Action) async -> ServiceReply {
        switch action {
        case .attach(let selection):
            if runtime == nil {
                guard let owner = try? create(selection) else { return .unavailable }
                registration = selection
                runtime = owner
                owner.start()
            }
            guard registration == selection else { return .unavailable }
        case .resume(let selection):
            guard runtime != nil else { return .inactive }
            guard registration == selection else { return .unavailable }
        case .status(let session):
            guard session == id else { return .unavailable }
        case .perform(let session, let command):
            guard session == id, let state = runtime?.state else { return .unavailable }
            return current(problem: apply(command, to: state))
        case .quit(let session):
            guard session == id, runtime != nil else { return .unavailable }
            if await stop() { return .stopped }
            return current(problem: String(localized: "Sleep settings could not be restored. The service is still running. Retry before quitting."))
        }
        return current()
    }

    private func current(problem: String? = nil) -> ServiceReply {
        guard let state = runtime?.state else { return .unavailable }
        let warning: String?
        if let issue = state.trustWarning ?? state.sleepError ?? state.assertionError ?? state.displayError {
            warning = issue
        } else if state.relayEnabled && state.relayStates.values.contains(where: {
            if case .failed = $0 { true } else { false }
        }) {
            warning = String(localized: "Check the port and connection status under Network & Relay in the full dashboard.")
        } else {
            warning = state.configuration?.problem
                ?? state.cliProblem ?? state.lastErrorMessage ?? state.notifications.problem ?? state.statusNotice
        }
        return .current(id, ServiceSnapshot(
            status: state.localStatus(), workDisplays: state.workDisplayStatuses,
            displayRevision: state.workDisplays.revision, paired: state.pairedPeers.count,
            connected: state.connectedPeers.count, listeningPort: state.listeningPort,
            keepDisplayAwake: state.keepDisplayAwake, warning: warning,
            canRestoreSystemSleep: state.canRestoreSystemSleep
        ), problem: problem)
    }

    private func apply(_ command: ServiceCommand, to state: AppState) -> String? {
        let accepted: Bool
        switch command {
        case .mode(let mode, let duration):
            accepted = state.setAwakeMode(mode, duration: duration)
        case .cancelTimer:
            state.cancelTimer()
            accepted = state.expiresAt == nil
        case .lock:
            accepted = state.lockScreen()
        case .restoreSleep:
            state.restoreSystemSleep()
            accepted = true
        case .retryRevocations:
            state.retryRevocations()
            accepted = !state.needsTrustRetry
        case .reload:
            accepted = state.configuration?.reload() == true
        case .displayAwake(let enabled):
            state.setKeepDisplayAwake(enabled)
            accepted = state.keepDisplayAwake == enabled
        case .strategy(let strategy):
            guard !strategy.usesSystemDisableSleep else {
                return String(localized: "Administrator strategies require the full dashboard.")
            }
            state.setClamshellStrategy(strategy)
            accepted = state.clamshellStrategy == strategy
        case .workDisplay(let profile, let mounted, let revision):
            do {
                try state.changeWorkDisplay(id: profile, mounted: mounted, revision: revision)
                accepted = true
            } catch {
                return error.localizedDescription
            }
        }
        return accepted ? nil : String(localized: "The service couldn’t apply this change. Check the current status.")
    }

    /// Shared by XPC quit and SIGTERM. Reject new work during an authorization
    /// prompt. A failed restore leaves the same owner available for recovery.
    func stop() async -> Bool {
        guard !ending else { return finished }
        ending = true
        if let state = runtime?.state, state.needsTerminationCleanup,
           !(await state.prepareForTermination()) {
            ending = false
            return false
        }
        finish()
        return true
    }

    func finish() {
        ending = true
        runtime?.finish()
        runtime = nil
        finished = true
    }
}
