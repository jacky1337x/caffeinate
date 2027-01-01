import AppKit
import CaffeinateCore
import Testing

@MainActor
struct SessionRuntimeTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }

    private func removeDirectory() { try? FileManager.default.removeItem(at: folder) }

    @Test func sessionLockCoversAllResourcesIncludingWhenCLIDisabled() throws {
        defer { removeDirectory() }
        do {
            let first = try SessionLease(directory: folder)
            #expect(!first.interrupted)
            #expect(throws: SessionLease.Failure.inUse) { try SessionLease(directory: folder) }
            withExtendedLifetime(first) {}
        }
        do {
            let next = try SessionLease(directory: folder)
            #expect(next.interrupted)
            next.markCleanExit()
            #expect(throws: SessionLease.Failure.inUse) { try SessionLease(directory: folder) }
            withExtendedLifetime(next) {}
        }
        let clean = try SessionLease(directory: folder)
        #expect(!clean.interrupted)
        clean.markCleanExit()
    }

    @Test func refusesSubstitutedSessionMarker() throws {
        defer { removeDirectory() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = folder.appending(path: "unrelated")
        try Data([11]).write(to: other)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "session.lock"), withDestinationURL: other)
        #expect(throws: SessionLease.Failure.unavailable) { try SessionLease(directory: folder) }
        #expect(try Data(contentsOf: other) == Data([11]))
    }

    @Test func wakeUsesCurrentPowerBeforeRevertingATimer() throws {
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown(); removeDirectory() }
        rig.app.setClamshellStrategy(.virtualDisplayAlways)
        #expect(rig.app.setAwakeMode(.standard, duration: .minutes(30)))
        let count = rig.created
        let center = NotificationCenter()
        let runtime = try SessionRuntime(lease: SessionLease(directory: folder), state: rig.app, center: center)
        runtime.start()
        runtime.start()
        rig.app.expiresAt = .distantPast
        rig.sample.isOnACPower = false
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(rig.app.expiresAt == nil && rig.app.awakeMode == .clamshellShield)
        #expect(rig.app.virtualDisplayState == .paused && !rig.app.isSystemAssertionActive)
        #expect(rig.created == count && rig.writes.isEmpty)
        #expect(rig.app.diagnostics.entries.filter { $0.signal == .systemDidWake }.count == 1)
        runtime.finish()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(rig.app.diagnostics.entries.filter { $0.signal == .systemDidWake }.count == 1)
        #expect(rig.held.isEmpty)
    }

    @Test func unexpectedTerminationIsReportedAndCleanQuitEndsTheTimer() throws {
        defer { removeDirectory() }
        do { _ = try SessionLease(directory: folder) }
        let rig = PowerRig(configFile: file, bootstrap: false)
        let runtime = try SessionRuntime(lease: SessionLease(directory: folder), state: rig.app, center: NotificationCenter())
        runtime.start()
        #expect(rig.app.statusNotice != nil && rig.app.previousExitInterrupted)
        #expect(rig.app.setDuration(.minutes(20)))
        let before = rig.held
        rig.app.startup.setIconVisible(false)
        #expect(rig.held == before && rig.app.expiresAt != nil)
        #expect(runtime.shouldTerminate { _ in Issue.record("Unexpected deferred reply") } == .terminateNow)
        runtime.finish()
        runtime.finish()
        runtime.start()
        #expect(rig.app.expiresAt == nil && rig.defaults.object(forKey: "caffeinate.expiresAt") == nil)
        #expect(rig.held.isEmpty && !rig.app.setDuration(.minutes(10)))
    }

    @Test func failedQuitReappliesLatestFileAndSampleAndRepliesOnce() async throws {
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown(); removeDirectory() }
        let runtime = try SessionRuntime(lease: SessionLease(directory: folder), state: rig.app, center: NotificationCenter())
        runtime.start()
        rig.app.setClamshellStrategy(.hybrid)
        rig.app.setRelayEnabled(true)
        await rig.sleep.waitUntilSettled()
        rig.delayNextWrite = true
        rig.deny = true
        var replies: [Bool] = []
        #expect(runtime.shouldTerminate { replies.append($0) } == .terminateLater)
        #expect(runtime.shouldTerminate { replies.append($0) } == .terminateLater)
        try await rig.waitForWrite()
        let revision = try file.read().revision
        _ = try file.update(["network.relay.enabled": "false", "interfaces.cli": "false",
                             "power.keepDisplayAwake": "true"], expectedRevision: revision)
        #expect(rig.app.configuration?.reload() == true)
        rig.send(ac: false, locked: true)
        rig.pausedWrite?.resume()
        for _ in 0..<150 where replies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(replies == [false])
        #expect(!rig.app.telemetry.isOnACPower && rig.app.telemetry.isScreenLocked)
        #expect(!rig.app.relayEnabled && rig.app.keepDisplayAwake && !rig.app.isDisplayAssertionActive)
        #expect(rig.app.awakeMode == .off && rig.held.isEmpty && rig.app.sleepError != nil)
        #expect(rig.writes == [true, false])
        let url = file.url
        await #expect(throws: (any Error).self) {
            _ = try await Task.detached {
                try LocalControlClient.request(JSONEncoder().encode(ControlRequest(action: .status)), configURL: url)
            }.value
        }
        rig.deny = false
        #expect(runtime.shouldTerminate { replies.append($0) } == .terminateLater)
        for _ in 0..<150 where replies.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(replies == [false, true] && rig.writes == [true, false, false])
        runtime.finish()
    }

    @Test func startupRestoreHasPriorityOverAnAdministratorStrategy() async {
        let rig = PowerRig {
            $0.set(true, forKey: "caffeinate.sleepDisabledByApp")
            $0.set(ClamshellStrategy.hybrid.rawValue, forKey: "caffeinate.clamshellStrategy")
        }
        defer { rig.app.shutdown() }
        rig.disabled = true
        rig.deny = true
        rig.app.setClamshellStrategy(.hybrid)
        #expect(!rig.app.setAwakeMode(.clamshellShield, strategy: .systemDisableSleep))
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.sleepError != nil && rig.app.canRestoreSystemSleep)
        rig.app.setClamshellStrategy(.systemDisableSleep)
        #expect(!rig.app.clamshellStrategy.usesSystemDisableSleep && rig.writes == [false])
        rig.deny = false
        rig.app.retrySleepChange()
        await rig.sleep.waitUntilSettled()
        #expect(!rig.app.canRestoreSystemSleep && rig.writes == [false, false])
        #expect(rig.app.clamshellStrategy == .virtualDisplayOnLock)
    }
}
