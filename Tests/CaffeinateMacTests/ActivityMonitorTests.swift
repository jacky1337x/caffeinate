import CaffeinateCore
import Foundation
import Testing

@MainActor
struct ActivityMonitorTests {
    private func screen(_ id: UInt32, builtin: Bool = false, virtual: Bool = false) -> DisplayInfo {
        DisplayInfo(id: id, name: "Private display", width: 1280, height: 720,
                    isBuiltin: builtin, isMain: false, isVirtual: virtual)
    }

    @Test func overlappingLossesMustRecoverByIdentityOrExplicitAcknowledgement() {
        let log = ActivityMonitor()
        let start = ContinuousClock.now
        let first = screen(1), second = screen(2), replacement = screen(3)
        log.observeDisplays([first, second, screen(4, builtin: true), screen(5, virtual: true)])
        log.observeDisplays([first, second])
        #expect(log.interruptions == 0 && log.missingCount == 0)
        log.observeDisplays([second], instant: start)
        log.observeDisplays([], instant: start + .milliseconds(40))
        #expect(log.interruptions == 1 && log.missingCount == 2)
        log.observeDisplays(nil)
        log.acceptArrangement()
        #expect(log.missingCount == nil && log.lossStartedAt != nil)
        log.observeDisplays([first, replacement], instant: start + .milliseconds(200))
        #expect(log.missingCount == 1 && log.entries.allSatisfy { $0.level != .recovery })
        log.observeDisplays([first, second, replacement], instant: start + .seconds(1))
        #expect(log.missingCount == 0 && log.lossStartedAt == nil && log.entries.first?.level == .recovery)
        log.observeDisplays([first, second])
        #expect(log.interruptions == 2)
        log.acceptArrangement()
        #expect(log.entries.first?.level == .info && log.missingCount == 0)
        log.observeDisplays([first, second])
        #expect(log.interruptions == 2)
    }

    @Test func repeatedSamplesAndShortFlapsDoNotFloodAlerts() {
        let log = ActivityMonitor()
        let start = ContinuousClock.now
        var posted: [MonitorAlert] = []
        log.onAlert = { posted.append($0) }
        func update(_ seconds: Int, failed: Bool) {
            log.reconcile(tasks: [], failedSleep: failed, failedShield: false, failedAssertion: false,
                          instant: start + .seconds(seconds))
        }
        update(0, failed: true)
        update(1, failed: true)
        #expect(log.entries.count == 1 && posted == [.sleepRestore])
        update(2, failed: false)
        #expect(log.entries.first?.level == .recovery && log.alerts.isEmpty)
        update(3, failed: true)
        #expect(log.alerts == [.sleepRestore] && posted == [.sleepRestore])
        log.recordGap(6500)
        update(4, failed: false)
        #expect(log.alerts == [.observationGap] && posted == [.sleepRestore, .observationGap])
        log.acknowledgeGap()
        update(60, failed: true)
        #expect(log.alerts == [.sleepRestore] && posted == [.sleepRestore, .observationGap, .sleepRestore])
        for _ in 0...ActivityMonitor.capacity { log.record(.screensDidWake) }
        #expect(log.entries.count == ActivityMonitor.capacity && log.alerts == [.sleepRestore])
    }

    @Test func localNotificationsRequireExplicitPermissionAndNeverReceiveTaskMetadata() async throws {
        let domain = "caffeinate.test.notice." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var prompts = 0
        var messages: [MonitorAlert] = []
        let center = MonitorNotifications(defaults: defaults, readPermission: { prompts == 2 ? .allowed : .notRequested }, authorize: {
            prompts += 1
            return prompts == 2
        }, deliver: { messages.append($0) })
        center.post(.taskFailed)
        #expect(prompts == 0 && !center.enabled && messages.isEmpty)
        await center.setEnabled(true)
        #expect(!center.enabled && center.problem != nil)
        await center.setEnabled(true)
        #expect(center.enabled && center.problem == nil)
        center.post(.taskWaiting)
        for _ in 0..<100 where messages.isEmpty { await Task.yield() }
        #expect(messages == [.taskWaiting])
        await center.setEnabled(false)
        center.post(.taskStale)
        await Task.yield()
        #expect(messages == [.taskWaiting] && prompts == 2)
    }

    @Test func progressOnlyUpdatesPreserveEvidenceAroundDisplayChanges() throws {
        let log = ActivityMonitor()
        let tasks = AgentTaskStore()
        tasks.onChange = { log.recordTask($0) }
        tasks.onProgress = { log.recordTask($0, progressOnly: true) }
        func report(_ value: Int) throws {
            try tasks.submit(.init(source: "tool", id: "job", state: .running, progress: value,
                                   title: "Private task title", ttl: 300))
        }
        log.observeDisplays([screen(1)])
        try report(1)
        try report(10)
        try report(20)
        try report(20)
        #expect(log.entries.count == 2)
        log.observeDisplays([])
        try report(30)
        let observations = log.entries.filter { $0.source == .tasks }
        #expect(observations.count == 3 && log.entries[1].source == .displays)
        #expect(observations.allSatisfy { !$0.detail.contains("Private task title") })
        log.forgetTasks(id: "tool:job")
        #expect(log.entries.count == 1 && log.entries[0].source == .displays)
    }

    @Test func disabledSamplingHasNoSideEffectsAndSleepBreaksTheBaseline() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = ConfigFile(url: folder.appending(path: "config.jsonc"))
        var reads = 0
        let sampler = PerformanceMonitor {
            reads += 1
            return .init(usedMemoryBytes: 100, totalMemoryBytes: 200)
        }
        let rig = PowerRig(configFile: file, performance: sampler)
        defer {
            rig.app.shutdown()
            try? FileManager.default.removeItem(at: folder)
        }
        let app = rig.app
        let requests = rig.held
        app.handleTick()
        #expect(reads == 0 && sampler.history.isEmpty)
        app.setMonitoring(.performance, enabled: true)
        #expect(reads == 1 && app.monitoringSummary.usedMemoryBytes == 100)
        let stamp = try #require(sampler.latest?.timestamp)
        app.handleTick(now: stamp.addingTimeInterval(1))
        #expect(reads == 1)
        app.handleTick(now: stamp.addingTimeInterval(2))
        #expect(reads == 2)
        app.workspaceSignal(.systemWillSleep)
        #expect(sampler.history.isEmpty)
        app.workspaceSignal(.systemDidWake)
        #expect(reads == 3 && sampler.history.count == 1)
        app.setMonitoring(.performance, enabled: false)
        app.handleTick(now: stamp.addingTimeInterval(4))
        #expect(reads == 3 && sampler.history.isEmpty && app.monitoringSummary.usedMemoryBytes == nil)
        #expect(rig.held == requests && rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func v1MonitoringInsertionIsOptionalAndClosed() throws {
        let initial = try PowerPreferences.initial()
        let legacy = String(decoding: initial.data, as: UTF8.self)
            .replacingOccurrences(of: #"  "monitoring": { "performance": false, "tasks": false },"#, with: "  // leave me alone")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let doc = try ConfigDocument(data: Data(legacy.utf8))
        #expect(doc.values["monitoring.tasks"] == "false" && !legacy.contains("monitoring"))
        #expect(try doc.updating(["monitoring.tasks": "false"]).data == doc.data)
        let enabled = try doc.updating(["monitoring.tasks": "true", "power.keepDisplayAwake": "true"])
        #expect(PowerPreferences(enabled).tasks && !PowerPreferences(enabled).performance)
        #expect(String(decoding: enabled.data, as: UTF8.self).contains("// leave me alone\r\n"))
        for invalid in ["monitoring.share", "monitoring.notifications"] {
            #expect(throws: ConfigIssue.self) { try enabled.updating([invalid: "true"]) }
        }
        #expect(throws: ConfigIssue.self) { try doc.updating(["monitoring.tasks": "unknown"]) }
        for invalid in [#"{"performance":true}"#, #"{"performance":false,"tasks":1}"#,
                        #"{"performance":true,"tasks":false,"share":true}"#] {
            let value = legacy.replacingOccurrences(of: "// leave me alone", with: "\"monitoring\": \(invalid),")
            #expect(throws: ConfigIssue.self) { try ConfigDocument(data: Data(value.utf8)) }
        }
    }
}
