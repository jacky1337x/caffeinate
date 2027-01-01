import Foundation
import Testing

private final class MonitoringBundleMarker: NSObject {}

/// Exercise the executable against a private socket and a simulated Mac.
/// All command invocations select the temporary configuration explicitly.
@MainActor
struct MonitoringCLITests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }
    private let source = "private-source"
    private let id = "private-job-7"
    private let title = "PRIVATE-TITLE 编译與測試 ⑤"

    private func cleanUp(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private func cli(_ args: String..., code: Int32 = 0) async throws -> [String: Any] {
        let executable = Bundle(for: MonitoringBundleMarker.self).bundleURL
            .deletingLastPathComponent().appending(path: "caff")
        let invocation = ["--config", file.url.path, "--json"] + args
        let (exitCode, output) = try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = executable
            process.arguments = invocation
            process.standardOutput = pipe
            try process.run()
            let response = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, response)
        }.value
        #expect(exitCode == code)
        let reply = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
        #expect(reply["ok"] as? Bool == (code == 0))
        return reply
    }

    private func enable(_ value: Bool) async throws {
        try await cli("config", "set", "monitoring.tasks", String(value))
        try await cli("config", "reload")
    }

    private func records(_ reply: [String: Any]) throws -> [AgentTaskRecord] {
        let tasks = try #require(reply["tasks"] as? [[String: Any]])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([AgentTaskRecord].self, from: JSONSerialization.data(withJSONObject: tasks))
    }

    private func expectRedacted(_ data: Data) {
        let raw = String(decoding: data, as: UTF8.self)
        for marker in [source, id, "PRIVATE-TITLE"] { #expect(!raw.contains(marker)) }
    }

    @Test func optInAndDisableClearReportsWithoutTouchingPower() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        rig.send(ac: true, locked: true)
        rig.app.setDuration(.minutes(30))
        let deadline = try #require(rig.app.expiresAt)
        let screen = try #require(rig.keeper.activeDisplayID)
        let held = rig.held
        let rejected = try await cli("tasks", "report", source, id, "running", code: 1)
        #expect(rejected["result"] as? String == "tasksDisabled")
        let monitor = try await cli("monitor")
        let summary = try #require(monitor["monitoring"] as? [String: Any])
        for key in ["runningTasks", "waitingTasks", "failedTasks", "staleTasks"] { #expect(summary[key] == nil) }
        try await enable(true)
        let initial = try await cli("tasks", "list")
        #expect(try records(initial).isEmpty)
        try await cli("tasks", "report", source, id, "waiting", "--title", title)
        try await enable(false)
        let disabled = try await cli("tasks", "list", code: 1)
        #expect(disabled["result"] as? String == "tasksDisabled" && disabled["tasks"] == nil)
        let removal = try await cli("tasks", "remove", source, id, code: 1)
        #expect(removal["result"] as? String == "tasksDisabled")
        try await enable(true)
        let empty = try await cli("tasks", "list")
        #expect(try records(empty).isEmpty)
        #expect(rig.app.expiresAt == deadline && rig.held == held && rig.keeper.activeDisplayID == screen)
        #expect(rig.writes.isEmpty && rig.lockRequests == 0)
    }

    @Test func scopedUpdatesAndRemovalKeepDetailsOutOfSummariesAndFiles() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        try await enable(true)
        let original = try file.read().data
        try await cli("tasks", "report", "other", id, "failed")
        try await cli("tasks", "report", source, id, "running", "--progress", "10")
        let update = try await cli("tasks", "report", source, id, "waiting", "--title", title,
                                   "--progress", "39", "--ttl", "60")
        let updated = try records(update)
        #expect(updated.count == 1)
        let record = try #require(updated.first)
        #expect(record.report == AgentTaskReport(source: source, id: id, state: .waiting,
                                                progress: 39, title: title, ttl: 60))
        #expect(!record.stale)
        let list = try await cli("tasks", "list")
        #expect(try records(list).map(\.id) == ["\(source):\(id)", "other:\(id)"])
        for command in ["monitor", "status", "explain"] {
            let result = try await cli(command)
            #expect(result["tasks"] == nil)
            expectRedacted(try JSONSerialization.data(withJSONObject: result))
            if command == "monitor" {
                let counts = try #require(result["monitoring"] as? [String: Any])
                #expect(counts["waitingTasks"] as? Int == 1 && counts["failedTasks"] as? Int == 1)
                #expect(counts["runningTasks"] as? Int == 0 && counts["staleTasks"] as? Int == 0)
            }
        }
        expectRedacted(try JSONEncoder().encode(rig.app.snapshot))
        let remaining = try await cli("tasks", "remove", source, id)
        #expect(try records(remaining).map(\.id) == ["other:\(id)"])
        try await cli("tasks", "remove", source, id, code: 1)
        #expect(try file.read().data == original)
        #expect(try file.readLastGood().data == original)
    }

    @Test func expiredReportIsNotCountedAsRunningAndMayRecover() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        try await enable(true)
        try await cli("tasks", "report", source, id, "running", "--progress", "42", "--ttl", "15")
        rig.app.handleTick(now: Date().addingTimeInterval(20))
        let list = try await cli("tasks", "list")
        #expect(try records(list).first?.stale == true)
        let result = try await cli("monitor")
        let counts = try #require(result["monitoring"] as? [String: Any])
        #expect(counts["runningTasks"] as? Int == 0 && counts["staleTasks"] as? Int == 1)
        #expect(counts["failedTasks"] as? Int == 0)
        let recovery = try await cli("tasks", "report", source, id, "running")
        let restored = try #require(try records(recovery).first)
        #expect(!restored.stale && restored.report.progress == nil)
    }

    @Test func invalidInputAndBrokenConfigurationCannotSubmitTasks() async throws {
        let rig = PowerRig(configFile: file)
        defer { cleanUp(rig) }
        try await enable(true)
        try await cli("tasks", "report", source, id, "running", "--progress", "101", code: 2)
        try await cli("tasks", "report", source, id, "running", "--ttl", "20", "--ttl", "25", code: 2)
        try await cli("tasks", "report", source, id, "unknown", code: 2)
        try await cli("tasks", "remove", "../tool", id, code: 2)
        let original = try file.read().data
        let malformed = Data("{".utf8)
        try malformed.write(to: file.url, options: .atomic)
        let rejected = try await cli("tasks", "report", source, id, "running", code: 1)
        #expect(rejected["tasks"] == nil)
        #expect(try Data(contentsOf: file.url) == malformed)
        try original.write(to: file.url, options: .atomic)
        try await cli("config", "reload")
        let list = try await cli("tasks", "list")
        #expect(try records(list).isEmpty)
        #expect(rig.lockRequests == 0 && rig.writes.isEmpty)
    }

    @Test func relaunchPreservesOptInWithoutRestoringJobs() async throws {
        let first = PowerRig(configFile: file)
        defer { cleanUp(first) }
        try await enable(true)
        try await cli("tasks", "report", source, id, "running", "--title", title)
        first.app.shutdown()
        try await cli("tasks", "list", code: 1)
        let second = PowerRig(configFile: file)
        defer { second.app.shutdown() }
        let list = try await cli("tasks", "list")
        #expect(try records(list).isEmpty)
        #expect(second.lockRequests == 0 && second.writes.isEmpty)
    }
}
