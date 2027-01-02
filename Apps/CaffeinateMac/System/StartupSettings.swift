import Foundation
import Observation
import ServiceManagement

/// Login is a system preference, never an imported configuration setting.
/// Re-read the actual registration after every attempt and on activation.
@MainActor @Observable
final class StartupSettings {
    enum Status: Equatable { case off, notFound, enabled, needsApproval, unavailable }

    let service: ServiceRegistration
    @ObservationIgnored var changeService: ((Bool) async -> Void)?
    private let read: () -> Status
    private let change: (Bool) async throws -> Void
    private let openSettings: () -> Void
    private(set) var status: Status?
    private(set) var changing = false
    private(set) var problem: String?
    var loginRequested: Bool { status == .enabled || status == .needsApproval }
    var canChangeLogin: Bool { !changing && status != nil && status != .unavailable }
    private let defaults: UserDefaults
    private static let showIconKey = "caffeinate.showMenuBarIcon"
    private(set) var showsIcon: Bool
    @ObservationIgnored var onIconChange: ((Bool) -> Void)?

    // macOS 27 can report notFound for a main app that has never been
    // registered. Allow a user-initiated attempt without assuming success.
    // A missing LaunchAgent plist is handled separately by ServiceRegistration.
    static func loginStatus(_ system: SMAppService.Status) -> Status {
        switch system {
        case .notRegistered: .off
        case .notFound: .notFound
        case .enabled: .enabled
        case .requiresApproval: .needsApproval
        @unknown default: .unavailable
        }
    }

    init(defaults: UserDefaults,
         service: ServiceRegistration? = nil,
         read: @escaping () -> Status = { StartupSettings.loginStatus(SMAppService.mainApp.status) },
         change: @escaping (Bool) async throws -> Void = { enabled in
             if enabled { try SMAppService.mainApp.register() }
             else { try await SMAppService.mainApp.unregister() }
         },
         openSettings: @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }) {
        self.defaults = defaults
        self.service = service ?? ServiceRegistration(defaults: defaults)
        self.showsIcon = defaults.object(forKey: Self.showIconKey) as? Bool ?? true
        self.read = read
        self.change = change
        self.openSettings = openSettings
    }

    func shouldShowDashboard(firstLaunch: Bool, login: Bool, requested: Bool) -> Bool {
        requested || (!login && (firstLaunch || !showsIcon))
    }

    func setIconVisible(_ visible: Bool) {
        guard visible != showsIcon else { return }
        showsIcon = visible
        defaults.set(visible, forKey: Self.showIconKey)
        onIconChange?(visible)
    }

    func refresh() {
        guard !changing else { return }
        let next = read()
        if next != status { problem = nil }
        status = next
    }

    func setLogin(_ enable: Bool) async {
        guard !changing else { return }
        refresh()
        guard canChangeLogin, loginRequested != enable else { return }
        changing = true
        problem = nil
        defer { changing = false }
        do { try await change(enable) }
        catch {
            // The user may have toggled the same item in System Settings.
            // The resulting system status is authoritative even on failure.
        }
        status = read()
        if enable ? !loginRequested : status != .off {
            problem = String(localized: "Couldn’t update the login item. Check the app’s location and signing, then try again.")
        }
    }

    func showLoginItems() { openSettings() }
}
