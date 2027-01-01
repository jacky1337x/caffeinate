import CaffeinateCore
import Foundation
import Testing

private final class TestBundleMarker: NSObject {}

@MainActor
struct ConfigurationIntegrationTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }

    private func cleanUp(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ConfigFileError.unavailable
    }

    /// Exercise the real executable and IPC path without starting a real
    /// application, using Keychain, or asking the operating system to lock.
    private func cli(_ args: String..., success: Bool = true) async throws -> [String: Any] {
        let binary = Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "caff")
        let path = file.url.path
        let (code, data) = try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = binary
            process.arguments = ["--config", path, "--json"] + args
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        }.value
        #expect((code == 0) == success)
        let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["ok"] as? Bool == success)
        return result
    }

    @Test func migratesOnceWithoutImportingAdministratorPolicy() throws {
        let rig = PowerRig(configFile: file) { defaults in
            defaults.set(AwakeMode.standard.rawValue, forKey: "caffeinate.awakeMode")
            defaults.set(ClamshellStrategy.hybrid.rawValue, forKey: "caffeinate.clamshellStrategy")
            defaults.set(true, forKey: "caffeinate.keepDisplayAwake")
        }
        defer { cleanUp(rig) }
        let doc = try file.read()
        #expect(PowerPreferences(doc).mode == .standard && rig.app.keepDisplayAwake)
        #expect(rig.app.clamshellStrategy == .virtualDisplayOnLock && rig.writes.isEmpty)
        #expect(rig.defaults.string(forKey: "caffeinate.clamshellStrategy") == "hybrid")
        rig.app.setKeepDisplayAwake(false)
        let saved = try file.read()
        #expect(saved.values["power.keepDisplayAwake"] == "false")
        #expect(saved.data == (try doc.updating(["power.keepDisplayAwake": "false"])).data)
        rig.app.shutdown()
        let second = PowerRig(configFile: file)
        defer { second.app.shutdown() }
        #expect(!second.app.keepDisplayAwake && second.app.awakeMode == .standard)
    }

    @Test func editorReplacementInPlaceEditsAndBrokenSave() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let original = try file.read()
        let changed = try original.updating(["power.keepDisplayAwake": "true", "clamshell.strategy": "virtualDisplayAlways"])
        try changed.data.write(to: file.url, options: .atomic)
        try await waitFor { rig.app.isDisplayAssertionActive && rig.keeper.isActive }
        try Data("{".utf8).write(to: file.url)
        try await waitFor { rig.app.configuration?.problem != nil }
        #expect(rig.app.isDisplayAssertionActive && rig.keeper.isActive)
        #expect(try file.readLastGood().data == changed.data)
        rig.send(ac: false, locked: true)
        #expect(!rig.keeper.isActive && !rig.app.isSystemAssertionActive)
        let session = try #require(rig.app.configuration)
        let preview = try #require(session.previewRestore())
        session.rollback(preview)
        #expect(session.problem == nil && !rig.keeper.isActive)
        rig.send(ac: true, locked: false)
        #expect(rig.keeper.isActive)
        try original.data.write(to: file.url)
        try await waitFor { !rig.keeper.isActive && !rig.app.keepDisplayAwake }
        #expect(rig.writes.isEmpty)
    }

    @Test func conflictDoesNotOverwriteAnEditorOrPreventStop() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let edited = try Data("// New comment\n".utf8) + file.read().data
        try edited.write(to: file.url, options: .atomic)
        rig.app.setKeepDisplayAwake(true)
        #expect(!rig.app.keepDisplayAwake && rig.app.configuration?.problem != nil)
        rig.app.setAwakeMode(.off)
        #expect(rig.held.isEmpty)
        #expect(try file.read().data == edited)
    }

    @Test func malformedFirstLaunchIsInertAndDoesNotOverwriteInput() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let malformed = Data(#"{"version":99}"#.utf8)
        try malformed.write(to: file.url)
        let rig = PowerRig(configFile: file) { defaults in
            defaults.set(ClamshellStrategy.hybrid.rawValue, forKey: "caffeinate.clamshellStrategy")
        }
        defer { cleanUp(rig) }
        #expect(rig.app.awakeMode == .off && !rig.app.lanServerEnabled)
        #expect(rig.held.isEmpty && rig.writes.isEmpty && rig.app.configuration?.problem != nil)
        #expect(try Data(contentsOf: file.url) == malformed)
    }

    @Test func cliPreviewCommitGuardAndRollback() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let original = try file.read()
        let preview = try await cli("config", "set", "power.keepAwake", "false", "--dry-run")
        #expect(preview["revision"] as? String == original.revision)
        #expect(try file.read().data == original.data)
        _ = try await cli("config", "set", "power.keepAwake", "false", "--revision", original.revision)
        _ = try await cli("config", "reload")
        #expect(rig.app.awakeMode == .off && rig.held.isEmpty)
        _ = try await cli("config", "set", "power.keepAwake", "true", "--revision", original.revision, success: false)
        _ = try await cli("config", "rollback")
        try await waitFor { rig.app.awakeMode == .clamshellShield }
        #expect(try file.read().data == original.data)
        let invalid = try await cli("config", "set", "network.relay.enabled", "1", success: false)
        #expect(invalid["field"] as? String == "network.relay.enabled")
        #expect(rig.writes.isEmpty)
    }

    @Test func relayPreviewAndHotReloadKeepDirectControlDisabled() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let preview = try await cli("config", "set", "network.relay.enabled", "true", "--dry-run")
        let plan = try #require(preview["plannedSettings"] as? [String: Any])
        #expect(plan["relayEnabled"] as? Bool == true)
        #expect(plan["lanEnabled"] as? Bool == false)
        #expect(!rig.app.relayEnabled)
        _ = try await cli("config", "set", "network.relay.enabled", "true")
        try await waitFor { rig.app.relayEnabled }
        #expect(!rig.app.lanServerEnabled && rig.app.listeningPort == nil && rig.app.relayStates.isEmpty)
        _ = try await cli("config", "rollback")
        try await waitFor { !rig.app.relayEnabled }
        #expect(rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func cancellingATimerUsesTheLatestConfigurationAndPermissions() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setDuration(.minutes(30))
        _ = try file.update(["power.keepAwake": "false"], expectedRevision: file.read().revision)
        let cancelled = try await cli("awake", "--cancel")
        let status = try #require(cancelled["status"] as? [String: Any])
        #expect(status["mode"] as? String == "off" && rig.held.isEmpty)
        #expect(status["previousExitInterrupted"] as? Bool == false)
        #expect(status["sleepRestorePending"] as? Bool == false)
        rig.app.setDuration(.minutes(30))
        let deadline = try #require(rig.app.expiresAt)
        _ = try file.update(["interfaces.cli": "false"], expectedRevision: file.read().revision)
        _ = try await cli("awake", "--cancel", success: false)
        #expect(rig.app.expiresAt == deadline)
    }

    @Test func localControlUsesLiveStateAndNeverReplaysLock() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.send(ac: false, locked: false)
        let result = try await cli("explain")
        let status = try #require(result["status"] as? [String: Any])
        #expect(status["virtualDisplay"] as? String == "paused")
        #expect(status["revision"] as? String == rig.app.configuration?.revision)
        let request = try await cli("lock")
        #expect(request["result"] as? String == "lockPending")
        #expect(rig.lockRequests == 1 && !rig.keeper.isActive)
        rig.send(ac: false, locked: true)
        let fresh = try await cli("status")
        #expect((fresh["status"] as? [String: Any])?["locked"] as? Bool == true)
        _ = try await cli("config", "reload")
        #expect(rig.lockRequests == 1)
        rig.app.setCLIEnabled(false)
        _ = try await cli("lock", success: false)
        #expect(rig.lockRequests == 1)
        rig.app.setCLIEnabled(true)
        _ = try await cli("status")
    }

    @Test func temporaryRequestKeepsDeadlineAndReadsNewBaseAtExpiry() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.app.setAwakeMode(.standard)
        rig.app.setAwakeMode(.off)
        let original = try file.read()
        _ = try await cli("awake", "--duration", "2h")
        let expiry = try #require(rig.app.expiresAt)
        #expect(rig.app.awakeMode == .standard && expiry.timeIntervalSinceNow > 7100)
        #expect(try file.read().data == original.data)
        let updated = try original.updating(["power.keepAwake": "true", "clamshell.enabled": "true"])
        try updated.data.write(to: file.url, options: .atomic)
        _ = try await cli("config", "reload")
        #expect(rig.app.expiresAt == expiry && rig.app.awakeMode == .standard)
        rig.send(ac: false, locked: true)
        rig.app.handleTick(now: expiry.addingTimeInterval(1))
        #expect(rig.app.awakeMode == .clamshellShield && rig.app.virtualDisplayState == .paused)
        #expect(rig.app.expiresAt == nil && !rig.keeper.isActive)
        #expect(try file.read().data == updated.data)
    }

    @Test func migratedTimerResumesOnceAndKeepsOriginalDeadline() throws {
        let expiry = Date().addingTimeInterval(900)
        let rig = PowerRig(configFile: file) { defaults in
            defaults.set(expiry, forKey: "caffeinate.expiresAt")
            defaults.set("standard", forKey: "caffeinate.awakeMode")
        }
        defer { cleanUp(rig) }
        #expect(rig.app.expiresAt == expiry && rig.app.awakeMode == .standard)
        #expect(try PowerPreferences(file.read()).mode == .off)
        rig.app.handleTick(now: expiry.addingTimeInterval(1))
        #expect(rig.app.awakeMode == .off && rig.held.isEmpty)
    }

    @Test func restartingWithATimerPreservesDeadlineAndCancellationRestoresBase() async throws {
        let first = PowerRig(configFile: file)
        defer { cleanUp(first) }
        first.app.setAwakeMode(.off)
        first.app.setDuration(.minutes(30))
        let expiry = try #require(first.app.expiresAt)
        let timerMode = try #require(first.defaults.string(forKey: "caffeinate.timedMode"))
        first.app.shutdown()

        let resumed = PowerRig(configFile: file) { defaults in
            defaults.set(expiry, forKey: "caffeinate.expiresAt")
            defaults.set(timerMode, forKey: "caffeinate.timedMode")
        }
        defer { resumed.app.shutdown() }
        #expect(resumed.app.expiresAt == expiry && resumed.app.awakeMode == .clamshellShield)
        _ = try await cli("awake", "--cancel")
        #expect(resumed.app.expiresAt == nil && resumed.app.awakeMode == .off)
        #expect(resumed.held.isEmpty && resumed.lockRequests == 0)
        #expect(try PowerPreferences(file.read()).mode == .off)
    }

    @Test func restoringConfigurationReevaluatesBatteryAndRejectsChangedBackup() throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        let session = try #require(rig.app.configuration)
        rig.app.setClamshellStrategy(.virtualDisplayAlways)
        rig.app.setClamshellStrategy(.virtualDisplayOnLock)
        rig.send(ac: false, locked: false)
        let proposal = try #require(session.previewRestore())
        session.rollback(proposal)
        #expect(rig.app.clamshellStrategy == .virtualDisplayAlways && rig.app.virtualDisplayState == .paused)
        #expect(rig.writes.isEmpty && !rig.keeper.isActive)
        let stale = try #require(session.previewRestore())
        let current = try file.read()
        try current.updating(["power.keepDisplayAwake": "true"]).data.write(to: file.backupURL)
        session.rollback(stale)
        #expect(session.problem != nil)
        #expect(try file.read().revision == current.revision)
    }

    @Test func cliDistinguishesMissingObservationsFromNegativeOnes() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.sample.lockStateKnown = false
        rig.sample.lidStateKnown = false
        rig.sample.powerSourceKnown = false
        rig.sample.displayListKnown = false
        rig.send(ac: false, locked: false)
        let result = try await cli("explain")
        let status = try #require(result["status"] as? [String: Any])
        for key in ["locked", "acPower", "lidClosed", "externalDisplays"] {
            #expect(status[key] == nil)
        }
        #expect((status["explanation"] as? [String: String])?["power"] == "unknown")
    }
}
