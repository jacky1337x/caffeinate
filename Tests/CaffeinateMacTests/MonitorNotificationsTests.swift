import Foundation
import Testing
import UserNotifications

@MainActor
struct MonitorNotificationsTests {
    private let domain = "caffeinate.test.notifications." + UUID().uuidString
    private var preferences: UserDefaults { UserDefaults(suiteName: domain)! }

    private func waitFor(_ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test func distinguishesAuthorizationFromAlertPresentation() {
        typealias Permission = MonitorNotifications.Permission
        #expect(Permission.resolve(.notDetermined, alerts: .disabled) == .notRequested)
        #expect(Permission.resolve(.denied, alerts: .enabled) == .denied)
        #expect(Permission.resolve(.provisional, alerts: .enabled) == .quiet)
        #expect(Permission.resolve(.authorized, alerts: .disabled) == .quiet)
        #expect(Permission.resolve(.authorized, alerts: .enabled) == .allowed)
    }

    @Test func settingsChangesDoNotPromptOrOverrideLocalPreference() async throws {
        let defaults = preferences
        defer { defaults.removePersistentDomain(forName: domain) }
        var current: MonitorNotifications.Permission = .notRequested
        var prompts = 0
        var delivered: [MonitorAlert] = []
        let notices = MonitorNotifications(defaults: defaults, readPermission: { current }, authorize: {
            prompts += 1
            return false
        }, deliver: { delivered.append($0) })

        await notices.refresh()
        #expect(notices.permission == .notRequested && !notices.enabled && prompts == 0)
        current = .denied
        await notices.setEnabled(true)
        #expect(!notices.enabled && notices.problem != nil && prompts == 0)
        current = .allowed
        await notices.refresh()
        #expect(!notices.enabled && notices.problem == nil)
        await notices.setEnabled(true)
        #expect(notices.enabled && prompts == 0)
        current = .denied
        notices.post(.displayLoss)
        try await waitFor { notices.permission == .denied }
        #expect(notices.enabled && notices.problem != nil && delivered.isEmpty)
        current = .quiet
        await notices.refresh()
        #expect(notices.problem == nil && notices.enabled)
        notices.post(.taskFailed)
        try await waitFor { delivered == [.taskFailed] }
        await notices.setEnabled(false)
        await notices.refresh()
        #expect(!notices.enabled && notices.permission == .quiet && prompts == 0)
    }

    @Test(arguments: [false, true])
    func lateGrantAfterDisableOrShutdownDoesNotOptIn(shutdown: Bool) async throws {
        let defaults = preferences
        defer { defaults.removePersistentDomain(forName: domain) }
        var current: MonitorNotifications.Permission = .notRequested
        var pending: CheckedContinuation<Bool, Never>?
        var requests = 0
        let notices = MonitorNotifications(defaults: defaults, readPermission: { current }, authorize: {
            requests += 1
            return await withCheckedContinuation { pending = $0 }
        }, deliver: { _ in Issue.record("Unexpected notification") })
        let enabling = Task { await notices.setEnabled(true) }
        try await waitFor { pending != nil }
        await notices.setEnabled(true)
        #expect(requests == 1 && notices.requesting)
        if shutdown { notices.stop() }
        else { await notices.setEnabled(false) }
        current = .allowed
        pending?.resume(returning: true)
        await enabling.value
        #expect(!notices.requesting && !notices.enabled)
        #expect(!MonitorNotifications(defaults: defaults, readPermission: { .allowed }).enabled)
    }

    @Test func olderReadCannotUndoARevocation() async throws {
        let defaults = preferences
        defer { defaults.removePersistentDomain(forName: domain) }
        var pending: CheckedContinuation<MonitorNotifications.Permission, Never>?
        let notices = MonitorNotifications(defaults: defaults, readPermission: {
            if pending == nil { return await withCheckedContinuation { pending = $0 } }
            return .denied
        })
        let first = Task { await notices.refresh() }
        try await waitFor { pending != nil }
        await notices.refresh()
        pending?.resume(returning: .allowed)
        await first.value
        #expect(notices.permission == .denied && !notices.enabled)
    }

    @Test func disableCancelsDeliveryEvenIfEnabledAgainDuringPermissionRead() async throws {
        let defaults = preferences
        defer { defaults.removePersistentDomain(forName: domain) }
        var pending: CheckedContinuation<MonitorNotifications.Permission, Never>?
        var reads = 0
        var delivered: [MonitorAlert] = []
        let notices = MonitorNotifications(defaults: defaults, readPermission: {
            reads += 1
            if reads == 2 { return await withCheckedContinuation { pending = $0 } }
            return .allowed
        }, deliver: { delivered.append($0) })
        await notices.setEnabled(true)
        notices.post(.taskFailed)
        try await waitFor { pending != nil }
        await notices.setEnabled(false)
        await notices.setEnabled(true)
        pending?.resume(returning: .allowed)
        notices.post(.displayLoss)
        try await waitFor { !delivered.isEmpty }
        #expect(delivered == [.displayLoss])
    }
}
