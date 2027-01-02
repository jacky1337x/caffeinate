import Foundation
import ServiceManagement
import Testing

@MainActor
struct StartupSettingsTests {
    private let domain = "caffeinate.startup.test." + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }
    private func cleanup() { defaults.removePersistentDomain(forName: domain) }

    @Test func firstLoginRegistrationCanStartFromNotFoundWithoutChangingTheService() async {
        defer { cleanup() }
        var actual = SMAppService.Status.notFound
        var changes: [Bool] = []
        let service = ServiceRegistration(defaults: defaults, read: { .unavailable }, change: { _ in
            Issue.record("Login must not change the background service")
        })
        service.refresh()
        let settings = StartupSettings(defaults: defaults, service: service,
            read: { StartupSettings.loginStatus(actual) }, change: { enabled in
                changes.append(enabled)
                actual = enabled ? .enabled : .notRegistered
            })
        #expect(!settings.canChangeLogin)
        settings.refresh()
        #expect(settings.canChangeLogin && !settings.loginRequested && settings.problem == nil)
        await settings.setLogin(false)
        #expect(changes.isEmpty)
        await settings.setLogin(true)
        #expect(settings.loginRequested && settings.status == .enabled && settings.problem == nil)
        await settings.setLogin(false)
        #expect(settings.status == .off && settings.problem == nil)
        #expect(changes == [true, false] && service.status == .unavailable && service.selection == nil)
    }

    @Test func missingLoginItemCanRetryAfterFailureAndStillNeedsSystemApproval() async {
        defer { cleanup() }
        var actual = SMAppService.Status.notFound
        var attempts = 0
        let settings = StartupSettings(defaults: defaults,
            read: { StartupSettings.loginStatus(actual) }, change: { _ in
                attempts += 1
                if attempts == 2 { actual = .requiresApproval }
                throw NSError(domain: "private-details", code: 1)
            })
        await settings.setLogin(true)
        #expect(settings.canChangeLogin && !settings.loginRequested && settings.problem != nil)
        #expect(settings.problem?.contains("private-details") == false)
        await settings.setLogin(true)
        #expect(settings.status == .needsApproval && settings.loginRequested && settings.problem == nil)
        actual = .enabled
        settings.refresh()
        #expect(settings.status == .enabled && attempts == 2)
        await settings.setLogin(false)
        #expect(settings.loginRequested && settings.problem != nil)
        actual = .notRegistered
        settings.refresh()
        #expect(!settings.loginRequested && settings.problem == nil)
    }

    @Test func registrationFollowsSystemStatusAndExternalChanges() async {
        defer { cleanup() }
        var actual = StartupSettings.Status.off
        var changes: [Bool] = []
        var opened = false
        let settings = StartupSettings(defaults: defaults, read: { actual }, change: { enabled in
            changes.append(enabled)
            actual = enabled ? .needsApproval : .off
        }, openSettings: { opened = true })
        #expect(settings.status == nil && settings.showsIcon)
        settings.refresh()
        #expect(changes.isEmpty && settings.status == .off)
        await settings.setLogin(true)
        await settings.setLogin(true)
        #expect(settings.status == .needsApproval && settings.problem == nil && !opened)
        settings.showLoginItems()
        #expect(opened)
        actual = .enabled
        settings.refresh()
        #expect(settings.status == .enabled)
        await settings.setLogin(false)
        #expect(changes == [true, false] && settings.status == .off)
        actual = .unavailable
        await settings.setLogin(true)
        #expect(changes == [true, false] && settings.status == .unavailable)
    }

    @Test func failureDoesNotPretendLoginIsEnabledOrExposeUnderlyingErrors() async {
        defer { cleanup() }
        var actual = StartupSettings.Status.off
        let settings = StartupSettings(defaults: defaults, read: { actual }, change: { _ in
            throw NSError(domain: "private-details", code: 1)
        })
        await settings.setLogin(true)
        #expect(settings.status == .off && !settings.changing)
        #expect(settings.problem?.contains("private-details") == false)
        actual = .enabled
        settings.refresh()
        #expect(settings.problem == nil && settings.status == .enabled)
    }

    @Test func aSlowLoginChangeCannotBeSubmittedTwice() async {
        defer { cleanup() }
        var count = 0
        var actual = StartupSettings.Status.off
        let (gate, release) = AsyncStream<Void>.makeStream()
        let settings = StartupSettings(defaults: defaults, read: { actual }, change: { _ in
            count += 1
            for await _ in gate {}
            actual = .enabled
        })
        let pending = Task { await settings.setLogin(true) }
        while !settings.changing { await Task.yield() }
        await settings.setLogin(true)
        release.finish()
        await pending.value
        #expect(count == 1 && settings.status == .enabled && !settings.changing)
    }

    @Test func hidingIconKeepsManualReopenAndDoesNotShowDashboardAtLogin() {
        defer { cleanup() }
        let settings = StartupSettings(defaults: defaults)
        #expect(settings.shouldShowDashboard(firstLaunch: true, login: false, requested: false))
        #expect(!settings.shouldShowDashboard(firstLaunch: false, login: false, requested: false))
        var visibility: [Bool] = []
        settings.onIconChange = { visibility.append($0) }
        settings.setIconVisible(false)
        settings.setIconVisible(false)
        #expect(visibility == [false])
        let restored = StartupSettings(defaults: defaults)
        #expect(!restored.showsIcon)
        #expect(restored.shouldShowDashboard(firstLaunch: false, login: false, requested: false))
        #expect(!restored.shouldShowDashboard(firstLaunch: false, login: true, requested: false))
        #expect(restored.shouldShowDashboard(firstLaunch: false, login: true, requested: true))
    }
}
