import Foundation
import Observation
import ServiceManagement

/// Independent of "Open at login". Changing the registration never transfers a
/// running session. Only a subsequent application launch can select a new owner.
@MainActor @Observable
final class ServiceRegistration {
    typealias Status = StartupSettings.Status
    static let plist = SessionEndpoint.production.name + ".plist"
    static let preference = "caffeinate.backgroundServiceID"
    private let defaults: UserDefaults
    private let makeRecovery: (UserDefaults) -> SystemSleepController
    private let read: () -> Status
    private let change: (Bool) async throws -> Void
    private(set) var status: Status?
    private(set) var changing = false
    private(set) var problem: String?
    private(set) var selection: UUID?

    var activeSelection: UUID? { status == .enabled ? selection : nil }

    init(defaults: UserDefaults,
         makeRecovery: @escaping (UserDefaults) -> SystemSleepController = { SystemSleepController(defaults: $0) },
         read: @escaping () -> Status = {
             switch SMAppService.agent(plistName: ServiceRegistration.plist).status {
             case .enabled: .enabled
             case .requiresApproval: .needsApproval
             case .notRegistered: .off
             case .notFound: .unavailable
             @unknown default: .unavailable
             }
         },
         change: @escaping (Bool) async throws -> Void = { enable in
             let agent = SMAppService.agent(plistName: ServiceRegistration.plist)
             if enable { try agent.register() }
             else { try await agent.unregister() }
         }) {
        self.defaults = defaults
        self.makeRecovery = makeRecovery
        self.read = read
        self.change = change
    }

    func refresh() {
        guard !changing else { return }
        let next = read()
        if status != next { problem = nil }
        status = next
        selection = defaults.string(forKey: Self.preference).flatMap(UUID.init(uuidString:))
    }

    /// A lost connection can mean either a missed acknowledgement or a
    /// crashed owner. Only an exclusive lease permits recovery. Never infer
    /// ownership of a global setting from the interrupted-exit byte.
    func finishAbandonedSession(whileHolding lease: SessionLease) async -> Bool {
        defer { withExtendedLifetime(lease) {} }
        let recovery = makeRecovery(defaults)
        if recovery.didEnableSleepDisabledByApp {
            recovery.request(false, retry: true)
            await recovery.waitUntilSettled()
            guard !recovery.didEnableSleepDisabledByApp else { return false }
        }
        AppState.clearStoredTimer(in: defaults)
        lease.markCleanExit()
        return true
    }

    /// Only the lease holder can unregister. macOS may immediately terminate
    /// an agent when it is unregistered, without waiting for power recovery.
    @discardableResult
    func setEnabled(_ enabled: Bool, whileHolding lease: SessionLease) async -> Bool {
        guard !changing else { return false }
        defer { withExtendedLifetime(lease) {} }
        refresh()
        changing = true
        problem = nil
        defer { changing = false }
        if enabled && status == .off || !enabled && (status == .enabled || status == .needsApproval) {
            do { try await change(enabled) } catch { /* Check the resulting system state below. */ }
        }
        status = read()
        if enabled, status == .enabled || status == .needsApproval {
            let id = selection ?? UUID()
            defaults.set(id.uuidString, forKey: Self.preference)
            selection = id
            return true
        }
        if !enabled, status == .off {
            defaults.removeObject(forKey: Self.preference)
            selection = nil
            return true
        }
        problem = String(localized: "Couldn’t change the background service. Check Login Items and the app’s location.")
        return false
    }
}
