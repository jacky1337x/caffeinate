import Foundation
import Testing

@MainActor
struct StartupSettingsTests {
    private let domain = "caffeinate.startup.test." + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }
    private func cleanup() { defaults.removePersistentDomain(forName: domain) }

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
