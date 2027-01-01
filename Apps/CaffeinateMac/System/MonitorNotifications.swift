import Foundation
import Observation
import UserNotifications

/// Only an explicit toggle may request authorization. The local preference
/// and current macOS permission are separate, and either can block delivery.
@MainActor
@Observable
final class MonitorNotifications {
    enum Permission: Equatable {
        case unknown, notRequested, denied, quiet, allowed

        var permitsDelivery: Bool { self == .allowed || self == .quiet }

        static func resolve(_ status: UNAuthorizationStatus, alerts: UNNotificationSetting) -> Self {
            switch status {
            case .notDetermined: .notRequested
            case .denied: .denied
            case .provisional: .quiet
            case .authorized: alerts == .enabled ? .allowed : .quiet
            @unknown default: .unknown
            }
        }
    }

    private let defaults: UserDefaults
    private let readPermission: () async -> Permission
    private let authorize: () async throws -> Bool
    private let deliver: (MonitorAlert) async throws -> Void
    private static let key = "caffeinate.monitoring.notifications"
    private(set) var enabled: Bool
    private(set) var requesting = false
    private(set) var permission: Permission = .unknown
    private(set) var problem: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var nextRead = 0
    @ObservationIgnored private var lastRead = 0
    @ObservationIgnored private var stopped = false

    init(defaults: UserDefaults,
         readPermission: @escaping () async -> Permission = {
             let settings = await UNUserNotificationCenter.current().notificationSettings()
             return Permission.resolve(settings.authorizationStatus, alerts: settings.alertSetting)
         },
         authorize: @escaping () async throws -> Bool = {
             try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
         },
         deliver: @escaping (MonitorAlert) async throws -> Void = { alert in
             let content = UNMutableNotificationContent()
             content.title = "Caffeinate"
             content.body = alert.title
             try await UNUserNotificationCenter.current().add(
                 UNNotificationRequest(identifier: "caffeinate." + alert.rawValue, content: content, trigger: nil))
         }) {
        self.defaults = defaults
        self.readPermission = readPermission
        self.authorize = authorize
        self.deliver = deliver
        enabled = defaults.bool(forKey: Self.key)
    }

    /// Concurrent status reads can finish out of order when returning from
    /// System Settings. Never replace a newer result with an older one.
    private func check(_ ticket: UUID) async -> Bool {
        guard !stopped, generation == ticket, !Task.isCancelled else { return false }
        nextRead += 1
        let read = nextRead
        let result = await readPermission()
        guard !stopped, generation == ticket, !Task.isCancelled else { return false }
        if read > lastRead {
            lastRead = read
            if result != permission { problem = nil }
            permission = result
            if enabled && !result.permitsDelivery {
                problem = String(localized: "Allow notifications for Caffeinate in System Settings.")
            }
        }
        return true
    }

    func refresh() async {
        guard !requesting else { return }
        _ = await check(generation)
    }

    func setEnabled(_ requested: Bool) async {
        guard !stopped, !requested || !requesting else { return }
        let ticket = UUID()
        generation = ticket
        problem = nil
        guard requested else {
            requesting = false
            enabled = false
            defaults.set(false, forKey: Self.key)
            return
        }
        requesting = true
        defer { if generation == ticket { requesting = false } }
        guard await check(ticket) else { return }
        var granted = true
        if permission == .notRequested {
            do {
                granted = try await authorize()
            } catch {
                guard generation == ticket, !Task.isCancelled else { return }
                problem = String(localized: "Couldn’t request notification access. Try again.")
                return
            }
            guard await check(ticket) else { return }
        }
        enabled = granted && permission.permitsDelivery
        if !enabled {
            problem = String(localized: "Allow notifications for Caffeinate in System Settings.")
        }
        defaults.set(enabled, forKey: Self.key)
    }

    func post(_ alert: MonitorAlert) {
        guard enabled, !stopped else { return }
        Task { @MainActor [weak self, generation] in
            guard let self, await self.check(generation), self.enabled, self.permission.permitsDelivery else { return }
            do {
                try await self.deliver(alert)
                if self.generation == generation && self.permission.permitsDelivery { self.problem = nil }
            } catch {
                guard self.generation == generation else { return }
                self.problem = String(localized: "Could not deliver the notification. Check System Settings.")
            }
        }
    }

    func stop() {
        stopped = true
        generation = UUID()
        requesting = false
    }
}
