import CaffeinateCore
import Foundation
import Testing

@MainActor
struct PowerDiagnosticsTests {
    private func screen(_ id: UInt32, virtual: Bool = false, builtIn: Bool = false) -> DisplayInfo {
        .init(id: id, name: "Private Screen \(id)", width: 1280, height: 720,
              isBuiltin: builtIn, isMain: false, isVirtual: virtual)
    }

    @Test(arguments: [ClamshellStrategy.virtualDisplayOnLock, .virtualDisplayAlways])
    func consecutiveExternalDisconnectsAndReturn(_ strategy: ClamshellStrategy) throws {
        let left = screen(21)
        let right = screen(22)
        let keeper = screen(1, virtual: true)
        let rig = PowerRig(displays: [left, right])
        defer { rig.app.shutdown() }
        rig.app.setClamshellStrategy(strategy)
        rig.sample.isClamshellClosed = true
        rig.send(ac: true, locked: strategy == .virtualDisplayOnLock)
        rig.setDisplays([left, right, keeper])
        let original = rig.keeper.activeDisplayID
        #expect(original != nil)
        rig.setDisplays([right, keeper])
        #expect(rig.app.snapshot.virtualDisplayState == .online)
        rig.setDisplays([keeper])
        #expect(rig.app.snapshot.virtualDisplayState == .onlyDisplay)
        #expect(rig.app.virtualDisplayState == .onlyDisplay)
        #expect(rig.app.displayDropoutCount == 2)
        let zero = try #require(rig.app.diagnostics.entries.last?.state)
        #expect(zero.externalDisplayCount == 0 && zero.virtualDisplay == .onlyDisplay)
        #expect(zero.acSystemAssertion && zero.idleAssertion && !zero.displayAssertion)
        rig.setDisplays([left, keeper])
        rig.setDisplays([left, right, keeper])
        #expect(rig.keeper.activeDisplayID == original && rig.created == 1)
        #expect(rig.app.displayDropoutCount == 2)
        #expect(rig.app.recentEvents.filter { $0.kind == .displayDisconnected }.count == 2)
        #expect(rig.app.recentEvents.filter { $0.kind == .displayConnected }.count == 2)
        #expect(rig.app.recentEvents.filter { $0.kind == .virtualDisplayMounted }.count == 1)
        #expect(rig.writes.isEmpty)
    }

    @Test func enumerationFailuresDoNotInventDisplayChanges() {
        let rig = PowerRig(known: false)
        defer { rig.app.shutdown() }
        let displays = [screen(21), screen(22), screen(9, builtIn: true)]
        rig.setDisplays(displays)
        rig.setDisplays(nil)
        #expect(rig.app.snapshot.displayListKnown == false)
        #expect(rig.app.diagnostics.entries.last?.state.externalDisplayCount == nil)
        rig.setDisplays(displays)
        #expect(rig.app.recentEvents.isEmpty && rig.app.displayDropoutCount == 0)
        rig.setDisplays(nil)
        rig.setDisplays([])
        #expect(rig.app.snapshot.displayListKnown == true)
        #expect(rig.app.displayDropoutCount == 2)
        #expect(rig.app.recentEvents.map(\.kind) == [.displayDisconnected])
        #expect(rig.app.diagnostics.entries.last?.state.externalDisplayCount == 0)
    }

    enum Order: CaseIterable { case powerFirst, displaysFirst, simultaneous }

    @Test(arguments: Order.allCases)
    func disconnectDockWhileLocked(_ order: Order) async {
        let rig = PowerRig(displays: [screen(31), screen(32)])
        defer { rig.app.shutdown() }
        rig.app.setClamshellStrategy(.hybrid)
        rig.sample.isClamshellClosed = true
        rig.send(ac: true, locked: true)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.snapshot.systemSleepDisabled && rig.keeper.isActive)
        switch order {
        case .powerFirst:
            rig.send(ac: false, locked: true)
            #expect(!rig.keeper.isActive)
            rig.setDisplays([])
        case .displaysFirst:
            rig.setDisplays([])
            #expect(rig.keeper.isActive)
            rig.send(ac: false, locked: true)
        case .simultaneous:
            rig.sample.displays = []
            rig.send(ac: false, locked: true)
        }
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true, false])
        #expect(rig.app.virtualDisplayState == .paused && !rig.app.isSystemAssertionActive)
        #expect(rig.app.isIdleAssertionActive && !rig.app.snapshot.systemSleepDisabled)
        #expect(rig.app.displayDropoutCount == 2)
        rig.send(ac: true, locked: true)
        await rig.sleep.waitUntilSettled()
        #expect(rig.created == 2 && rig.keeper.isActive && rig.app.isSystemAssertionActive)
        rig.app.setAwakeMode(.off)
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true, false, true, false] && rig.held.isEmpty)
    }

    @Test func cancelledQuitNeverReenablesOrRetriesWithoutUserAction() async {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.app.setClamshellStrategy(.hybrid)
        rig.send(ac: true, locked: true)
        await rig.sleep.waitUntilSettled()
        rig.deny = true
        rig.sample.idleSeconds += 1
        let restored = await rig.app.prepareForTermination()
        await rig.sleep.waitUntilSettled()
        #expect(!restored && rig.app.awakeMode == .off && rig.app.canRestoreSystemSleep)
        #expect(rig.app.sleepError != nil && rig.writes == [true, false])
        #expect(!rig.keeper.isActive && rig.created == 1 && rig.held.isEmpty)
        rig.deny = false
        rig.app.retrySleepChange()
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true, false, false] && rig.app.sleepError == nil)
    }

    @Test func reportsAssertionFailureAndRecovers() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.failAssertions = true
        rig.app.setKeepDisplayAwake(true)
        #expect(rig.app.assertionError != nil)
        #expect(!rig.app.snapshot.displayAssertionActive && rig.app.snapshot.idleAssertionActive)
        rig.failAssertions = false
        rig.send(ac: true, locked: true)
        #expect(rig.app.assertionError == nil && rig.app.isDisplayAssertionActive)
    }

    @Test func monotonicGapsAreIndependentOfSleepAndWallClock() throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let state = try #require(rig.app.diagnostics.entries.first?.state)
        let log = PowerDiagnostics()
        let base = ContinuousClock.now
        let now = Date()
        log.record(state, now: now, instant: base)
        log.record(state, now: now.addingTimeInterval(3600), instant: base + .seconds(1))
        #expect(log.entries.count == 1)
        log.record(state, now: now.addingTimeInterval(-60), instant: base + .milliseconds(6500))
        #expect(log.entries.last?.observationGapMilliseconds == 5500)
        #expect(log.entries.last?.elapsedMilliseconds == 6500)
        #expect(log.entries.allSatisfy { $0.signal == .sample })
        #expect(log.observationGaps == 1 && log.systemSleepNotices == 0)
        for signal in [PowerDiagnostics.Signal.screensDidSleep, .systemWillSleep, .systemDidWake, .screensDidWake] {
            rig.app.workspaceSignal(signal)
        }
        #expect(rig.app.diagnostics.entries.suffix(4).map(\.signal) == [.screensDidSleep, .systemWillSleep, .systemDidWake, .screensDidWake])
    }

    @Test func reportIsBoundedAndOmitsIdentitiesAndEventText() throws {
        let rig = PowerRig(displays: [screen(42)])
        defer { rig.app.shutdown() }
        rig.setDisplays([])
        rig.app.lockScreen(triggeredBy: "Private Phone")
        let history = rig.app.diagnostics
        let payload = try history.report(model: "Test", osVersion: "Test").json()
        let text = String(decoding: payload, as: UTF8.self)
        #expect(!text.contains("Private") && !text.contains(rig.app.snapshot.deviceId.uuidString))
        #expect(!text.contains(rig.app.localFingerprint) && !text.contains(rig.app.hostName))
        #expect(text.contains("externalDisconnects") && text.contains("virtualDisplay"))
        rig.app.workspaceSignal(.systemWillSleep)
        let initialCount = history.entries.count
        for _ in 0..<PowerDiagnostics.capacity { rig.app.workspaceSignal(.screensDidSleep) }
        let report = history.report(model: "Test", osVersion: "Test")
        #expect(report.omittedEntries == initialCount && report.entries.count == PowerDiagnostics.capacity)
        #expect(report.systemSleepNotices == 1)
    }

    @Test func legacyReportsDecodeWithoutInventingNewFacts() throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.online = false
        rig.send(ac: true, locked: true)
        rig.setDisplays(nil)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(rig.app.snapshot)
        let current = try decoder.decode(MacPowerSnapshot.self, from: data)
        #expect(current.virtualDisplayState == .connecting && current.displayListKnown == false)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["displayListKnown", "virtualDisplayFailed", "virtualDisplayConnecting"] {
            object.removeValue(forKey: key)
        }
        let legacy = try decoder.decode(MacPowerSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.displayListKnown == nil && legacy.virtualDisplayState == .disconnected)
    }

    @Test func wakeHonorsAnExpiredTimerBeforeRestoringProtection() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.app.setAwakeMode(.clamshellShield, duration: .minutes(30))
        rig.app.expiresAt = .distantPast
        rig.sample.isScreenLocked = true
        rig.app.workspaceSignal(.systemDidWake)
        #expect(rig.app.awakeMode == .off && rig.app.expiresAt == nil)
        #expect(rig.app.snapshot.isScreenLocked && rig.created == 0 && rig.held.isEmpty)
        #expect(rig.defaults.object(forKey: "caffeinate.expiresAt") == nil)
    }
}
