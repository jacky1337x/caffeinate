import CaffeinateCore
import Foundation
import Testing

@MainActor
struct AutomationPolicyTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }
    private let locked = AutomationRule(id: "locked", enabled: true, priority: 50,
                                        when: .init(locked: true),
                                        set: .init(mode: "clamshellShield", strategy: "virtualDisplayAlways"))
    private let plugged = AutomationRule(id: "plugged", enabled: true, priority: 10,
                                         when: .init(power: "ac"),
                                         set: .init(mode: "standard", keepDisplayAwake: true))

    private func cleanUp(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    private func save(_ rules: [AutomationRule], to rig: PowerRig) throws {
        try rig.app.saveAutomationRules(rules, expectedRevision: #require(rig.app.configuration?.revision))
    }

    @Test func eachSettingHasItsOwnWinnerAndBatteryProtectionStillApplies() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setAwakeMode(.off)
        try save([plugged, locked], to: rig)
        let original = try file.read()
        #expect(rig.app.awakeMode == .standard && rig.app.isDisplayAssertionActive)
        rig.send(ac: true, locked: true)
        #expect(rig.app.matchedRuleIDs == ["locked", "plugged"])
        #expect(rig.app.ruleSources == ["mode": "locked", "strategy": "locked", "keepDisplayAwake": "plugged"])
        #expect(rig.keeper.isActive && rig.app.snapshot.displayAssertionActive)
        rig.send(ac: false, locked: true)
        #expect(rig.app.matchedRuleIDs == ["locked"])
        #expect(rig.app.snapshot.awakeMode == .clamshellShield && rig.app.virtualDisplayState == .paused)
        #expect(!rig.keeper.isActive && !rig.app.isDisplayAssertionActive && !rig.app.isSystemAssertionActive)
        rig.send(ac: false, locked: false)
        #expect(rig.app.awakeMode == .off && rig.held.isEmpty && rig.app.ruleSources.isEmpty)
        #expect(try file.read().data == original.data)
        #expect(rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func manualSelectionsLastUntilTheWinningRuleChanges() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        try save([plugged, locked], to: rig)
        rig.app.setAwakeMode(.off)
        rig.app.setKeepDisplayAwake(false)
        rig.monitor.refreshNow()
        #expect(rig.held.isEmpty && rig.app.ruleSources.isEmpty)
        rig.send(ac: true, locked: true)
        #expect(rig.app.awakeMode == .clamshellShield && rig.keeper.isActive)
        #expect(!rig.app.keepDisplayAwake && rig.app.ruleSources["keepDisplayAwake"] == nil)
        rig.app.setClamshellStrategy(.virtualDisplayOnLock)
        #expect(rig.app.ruleSources["strategy"] == nil)
        rig.send(ac: true, locked: false)
        #expect(rig.app.awakeMode == .standard && !rig.app.keepDisplayAwake)
        rig.send(ac: false, locked: false)
        rig.send(ac: true, locked: true)
        #expect(rig.app.clamshellStrategy == .virtualDisplayAlways && rig.app.isDisplayAssertionActive)
        #expect(try PowerPreferences(file.read()).mode == .off)
    }

    @Test func timerOnlyMasksModeAndRestoresTheCurrentWinner() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        try save([plugged, locked], to: rig)
        rig.app.setDuration(.minutes(30))
        let end = try #require(rig.app.expiresAt)
        rig.send(ac: true, locked: true)
        #expect(rig.app.awakeMode == .standard && !rig.keeper.isActive)
        #expect(rig.app.modeAfterTimer == .clamshellShield)
        #expect(rig.app.ruleSources == ["strategy": "locked", "keepDisplayAwake": "plugged"])
        rig.app.handleTick(now: end)
        #expect(rig.app.awakeMode == .clamshellShield && rig.keeper.isActive)
        rig.app.setDuration(.minutes(10))
        try save([plugged], to: rig)
        #expect(rig.app.awakeMode == .clamshellShield && rig.app.modeAfterTimer == .standard)
        rig.app.cancelTimer()
        #expect(rig.app.awakeMode == .standard && !rig.keeper.isActive)
        #expect(rig.writes.isEmpty)
    }

    @Test func unknownValuesNeverMatchAndVirtualScreensDoNotCountAsExternal() throws {
        let rig = PowerRig(known: false, configFile: file)
        defer { cleanUp(rig) }
        let rule = AutomationRule(id: "alone", enabled: true, priority: 1,
                                  when: .init(power: "ac", locked: false, lidClosed: false, externalDisplays: "none"),
                                  set: .init(mode: "off"))
        try save([rule], to: rig)
        #expect(rig.app.matchedRuleIDs.isEmpty)
        let screen = DisplayInfo(id: 1, name: "Mock", width: 100, height: 100,
                                 isBuiltin: false, isMain: true, isVirtual: true)
        rig.setDisplays([screen])
        #expect(rig.app.awakeMode == .off)
        for key in [\SystemTelemetry.powerSourceKnown, \.lockStateKnown, \.lidStateKnown] {
            rig.sample[keyPath: key] = false
            rig.monitor.refreshNow()
            #expect(rig.app.matchedRuleIDs.isEmpty)
            rig.sample[keyPath: key] = true
        }
        rig.setDisplays([DisplayInfo(id: 2, name: "Dock", width: 100, height: 100,
                                    isBuiltin: false, isMain: true, isVirtual: false)])
        #expect(rig.app.matchedRuleIDs.isEmpty)
        rig.setDisplays([])
        #expect(rig.app.matchedRuleIDs == ["alone"])
    }

    @Test func disablingRollbackAndStaleEditsReevaluateWithoutOverwriting() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let session = try #require(rig.app.configuration)
        let old = try #require(session.revision)
        try save([plugged], to: rig)
        #expect(throws: ConfigFileError.conflict) {
            try rig.app.saveAutomationRules([], expectedRevision: old)
        }
        var disabled = plugged
        disabled.enabled = false
        try save([disabled], to: rig)
        #expect(rig.app.matchedRuleIDs.isEmpty && !rig.app.isDisplayAssertionActive)
        let preview = try #require(session.previewRestore())
        #expect(preview.summary.contains(plugged.id))
        session.rollback(preview)
        #expect(rig.app.isDisplayAssertionActive && rig.app.automationRules == [plugged])
        let changed = try Data("// external edit\n".utf8) + file.read().data
        try changed.write(to: file.url, options: .atomic)
        #expect(throws: ConfigFileError.conflict) { try save([], to: rig) }
        #expect(try file.read().data == changed)
    }

    @Test func ruleCannotActivateAnIdleAdministratorStrategy() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setAwakeMode(.standard)
        rig.app.setClamshellStrategy(.hybrid)
        try save([locked], to: rig)
        rig.send(ac: true, locked: true)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.clamshellStrategy == .virtualDisplayAlways && rig.keeper.isActive)
        #expect(rig.writes.isEmpty)
    }

    @Test func automationCannotResumeAdministratorProtectionAfterItTurnsOff() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setClamshellStrategy(.hybrid)
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true])
        try save([plugged], to: rig)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.awakeMode == .standard && rig.writes == [true, false])
        try save([], to: rig)
        rig.send(ac: true, locked: true)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.awakeMode == .clamshellShield && rig.keeper.isActive)
        #expect(rig.writes == [true, false])
    }

    @Test func failedQuitKeepsRulesAndDefaultModePausedDuringReload() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setClamshellStrategy(.hybrid)
        await rig.sleep.waitUntilSettled()
        rig.deny = true
        let ended = await rig.app.prepareForTermination()
        #expect(!ended && rig.app.sleepError != nil)
        try save([plugged], to: rig)
        rig.send(ac: true, locked: true)
        #expect(rig.app.awakeMode == .off && rig.held.isEmpty && !rig.keeper.isActive)
        #expect(!rig.app.setDuration(.minutes(10)))
        #expect(rig.app.expiresAt == nil && rig.writes == [true, false])
        rig.deny = false
        rig.app.restoreSystemSleep()
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.awakeMode == .off && !rig.app.canRestoreSystemSleep)
        #expect(rig.app.setAwakeMode(.standard))
        #expect(rig.app.isIdleAssertionActive && rig.writes == [true, false, false])
    }
}
