import CaffeinateCore
import Foundation
import Testing

@MainActor
struct MonitoringPrivacyTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }

    private func stop(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    private func report(_ state: AgentTaskReport.State) -> AgentTaskReport {
        AgentTaskReport(source: "local-tool-private", id: "private-job-reference", state: state,
                        progress: 41, title: "private-title-marker", ttl: 15)
    }

    @Test func sharingBeforeFirstSamplingTickIsFreshAndDoesNotAlterPowerOrFiles() throws {
        let rig = PowerRig(configFile: file)
        defer { stop(rig) }
        let app = rig.app
        rig.send(ac: true, locked: true)
        app.setDuration(.minutes(30))
        let expiry = try #require(app.expiresAt)
        let screen = try #require(rig.keeper.activeDisplayID)
        let held = rig.held
        let original = try file.read().data
        #expect(!app.shareMonitoring && app.snapshot.monitoring == nil)
        app.setMonitoringSharing(true)
        let first = app.snapshot
        let shared = try #require(first.monitoring)
        #expect(shared.sampledAt <= first.timestamp)
        #expect(shared.cpuPercent == nil && shared.runningTasks == nil)
        var phone = RemoteStatus()
        phone.connect(first.deviceId)
        let received = Date()
        phone.receive(first, now: received)
        #expect(phone.currentMonitoring(now: received) == shared)
        app.setMonitoringSharing(false)
        #expect(app.snapshot.monitoring == nil && !app.shareMonitoring)
        #expect(try file.read().data == original)
        #expect(!app.performanceEnabled && !app.tasksEnabled && !app.notifications.enabled)
        #expect(app.expiresAt == expiry && rig.keeper.activeDisplayID == screen)
        #expect(rig.held == held && rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func taskMetadataRemainsLocalEvenWhileSharingAndIsPurgedOnDisable() throws {
        let rig = PowerRig(configFile: file)
        defer { stop(rig) }
        let app = rig.app
        app.setMonitoring(.tasks, enabled: true)
        let task = try app.tasks.submit(report(.waiting))
        app.handleTick()
        #expect(app.snapshot.monitoring == nil)
        #expect(app.activity.entries.contains { $0.taskID == task.id })
        #expect(app.tasks.records.first?.report.title == task.report.title)
        app.setMonitoringSharing(true)
        let snapshot = app.snapshot
        let summary = try #require(snapshot.monitoring)
        #expect(summary.waitingTasks == 1 && summary.activeAlerts.contains("taskWaiting"))
        let wire = try WireFraming.makeJSONEncoder().encode(WireMessage.statusUpdate(snapshot))
        let reportData = try app.diagnostics.report(model: "test", osVersion: "test").json()
        let title = try #require(task.report.title)
        for payload in [wire, reportData] {
            let contents = String(decoding: payload, as: UTF8.self)
            for marker in [task.report.source, task.report.id, title, "\"progress\"", "\"taskID\""] {
                #expect(!contents.contains(marker))
            }
        }

        app.setMonitoringSharing(false)
        #expect(app.snapshot.monitoring == nil && app.tasks.records.count == 1)
        app.setMonitoringSharing(true)
        app.setMonitoring(.tasks, enabled: false)
        let disabled = try #require(app.snapshot.monitoring)
        #expect(disabled.runningTasks == nil && disabled.waitingTasks == nil)
        #expect(disabled.staleTasks == nil && disabled.failedTasks == nil)
        #expect(!disabled.activeAlerts.contains("taskWaiting"))
        #expect(app.tasks.records.isEmpty && !app.activity.entries.contains { $0.source == .tasks })
        app.setMonitoring(.tasks, enabled: true)
        #expect(app.snapshot.monitoring?.waitingTasks == 0 && app.tasks.records.isEmpty)
    }

    @Test func taskUpdatesExpireAndRecoverWithoutInferringFailure() throws {
        let rig = PowerRig(configFile: file)
        defer { stop(rig) }
        let app = rig.app
        app.setMonitoring(.tasks, enabled: true)
        app.setMonitoringSharing(true)
        let start = Date().addingTimeInterval(-60)
        func update(_ state: AgentTaskReport.State, at seconds: TimeInterval) throws -> MonitoringSummary {
            let time = start.addingTimeInterval(seconds)
            try app.tasks.submit(report(state), now: time)
            app.handleTick(now: time)
            return try #require(app.snapshot.monitoring)
        }

        let active = try update(.running, at: 0)
        #expect(active.runningTasks == 1 && active.staleTasks == 0)
        let waiting = try update(.waiting, at: 5)
        #expect(waiting.runningTasks == 0 && waiting.waitingTasks == 1)
        #expect(waiting.activeAlerts.contains("taskWaiting"))
        app.handleTick(now: start.addingTimeInterval(20))
        let expired = try #require(app.snapshot.monitoring)
        #expect(expired.waitingTasks == 0 && expired.staleTasks == 1 && expired.failedTasks == 0)
        #expect(!expired.activeAlerts.contains("taskWaiting") && expired.activeAlerts.contains("taskStale"))
        let resumed = try update(.running, at: 25)
        #expect(resumed.runningTasks == 1 && resumed.staleTasks == 0 && !resumed.activeAlerts.contains("taskStale"))
        let failed = try update(.failed, at: 30)
        #expect(failed.failedTasks == 1 && failed.runningTasks == 0 && failed.activeAlerts.contains("taskFailed"))
        app.clearTasks()
        #expect(app.snapshot.monitoring?.failedTasks == 0 && !app.activity.alerts.contains(.taskFailed))
        #expect(!app.activity.entries.contains { $0.source == .tasks })
    }

    @Test func overlappingDisplayLossAndEnumerationFailureHaveDistinctCounts() throws {
        let rig = PowerRig(known: false, configFile: file)
        defer { stop(rig) }
        let app = rig.app
        app.setMonitoringSharing(true)
        let initial = try #require(app.snapshot.monitoring)
        #expect(initial.disconnectedDisplays == nil && initial.displayInterruptions == 0)
        let screens: [DisplayInfo] = [11, 12].map { id in
            DisplayInfo(id: id, name: "Test", width: 1280, height: 720,
                        isBuiltin: false, isMain: false, isVirtual: false)
        }
        rig.setDisplays(screens)
        #expect(app.snapshot.monitoring?.disconnectedDisplays == 0)
        rig.setDisplays([screens[0]])
        rig.setDisplays([])
        let both = try #require(app.snapshot.monitoring)
        #expect(both.displayInterruptions == 1 && both.disconnectedDisplays == 2)
        #expect(app.snapshot.displayDropoutCount == 2 && both.activeAlerts.contains("displayLoss"))
        rig.setDisplays(nil)
        let unknown = try #require(app.snapshot.monitoring)
        #expect(unknown.disconnectedDisplays == nil && unknown.displayInterruptions == 1)
        rig.setDisplays(screens)
        let recovered = try #require(app.snapshot.monitoring)
        #expect(recovered.disconnectedDisplays == 0 && recovered.displayInterruptions == 1)
        #expect(!recovered.activeAlerts.contains("displayLoss"))
    }
}
