import Foundation
import Testing

@MainActor
struct AgentTaskStoreTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func task(_ id: String = "test", source: String = "build",
                      state: AgentTaskReport.State = .running, progress: Int? = nil,
                      title: String? = nil, ttl: Int = 300) -> AgentTaskReport {
        AgentTaskReport(source: source, id: id, state: state, progress: progress, title: title, ttl: ttl)
    }

    @Test func reportsSupportAllStatesAndExplicitBoundaries() throws {
        for state in AgentTaskReport.State.allCases {
            let input = ["build", "test", state.rawValue]
            #expect(try AgentTaskReport.parse(input) == task(state: state))
        }
        let token = String(repeating: "A", count: 64)
        let title = String(repeating: "測", count: 80)
        let parsed = try AgentTaskReport.parse([token, "A_b.c-0", "waiting", "--ttl", "86400",
                                                "--title", title, "--progress", "0"])
        #expect(parsed == task("A_b.c-0", source: token, state: .waiting, progress: 0, title: title, ttl: 86_400))
        let complete = try AgentTaskReport.parse(["build", "test", "succeeded", "--progress", "100", "--ttl", "15"])
        #expect(complete == task(state: .succeeded, progress: 100, ttl: 15))
    }

    @Test func rejectsMalformedOptionsAndDuplicateFlags() {
        let valid = ["build", "test", "running"]
        let invalid: [[String]] = [
            [], ["build", "test"], ["build", "test", "stale"], ["build", "test", "completed"],
            valid + ["garbage"], valid + ["--title"], valid + ["--extra", "1"],
            valid + ["--progress", "1.5"], valid + ["--ttl", "2h"],
            valid + ["--title", "--progress"], valid + ["--ttl", "15", "--ttl", "15"],
            valid + ["--title", "Compile", "--title", "Archive"],
            valid + ["--progress", "5", "--progress", "15"]
        ]
        for args in invalid {
            #expect(throws: AgentTaskError.self) { try AgentTaskReport.parse(args) }
        }
    }

    @Test func rejectsInvalidDecodedReportsBeforeMutation() throws {
        let store = AgentTaskStore()
        let original = try store.submit(task(), now: start)
        var callbacks = 0
        store.onChange = { _ in callbacks += 1 }
        var invalid = [
            task(ttl: 14), task(ttl: 86_401), task(progress: -1), task(progress: 101),
            task(title: ""), task(title: " "), task(title: "\nfinish"), task(title: "tab\there"),
            task(title: "a\u{2028}b"), task(title: "\u{0000}"), task(title: String(repeating: "屏", count: 81))
        ]
        for token in ["", "a b", ".a", "-a", "a:b", "a/b", "🛠", String(repeating: "a", count: 65)] {
            invalid.append(task(token))
            invalid.append(task(source: token))
        }
        for report in invalid {
            let decoded = try JSONDecoder().decode(AgentTaskReport.self, from: JSONEncoder().encode(report))
            #expect(throws: AgentTaskError.self) { try store.submit(decoded, now: start.addingTimeInterval(500)) }
        }
        #expect(store.records == [original] && callbacks == 0)
    }

    @Test func expiryAndRecoveryAreTransitionsButHeartbeatsAreNot() throws {
        let store = AgentTaskStore()
        var changes: [AgentTaskRecord] = []
        store.onChange = { changes.append($0) }
        try store.submit(task(progress: 10, title: "Compile", ttl: 15), now: start)
        try store.submit(task(progress: 40, title: "Archive", ttl: 15), now: start.addingTimeInterval(10))
        store.expire(now: start.addingTimeInterval(24.9))
        #expect(changes.count == 1 && store.records.first?.report.progress == 40)
        store.expire(now: start.addingTimeInterval(25))
        store.expire(now: start.addingTimeInterval(26))
        #expect(changes.count == 2 && changes.last?.stale == true)
        #expect(changes.last?.updatedAt == start.addingTimeInterval(10))
        #expect(changes.last?.report.state == .running)
        try store.submit(task(), now: start.addingTimeInterval(27))
        #expect(changes.count == 3 && changes.last?.stale == false)
        #expect(store.records.first?.report.progress == nil && store.records.first?.report.title == nil)
        try store.submit(task(state: .waiting, ttl: 15), now: start.addingTimeInterval(29))
        try store.submit(task(state: .waiting, ttl: 15), now: start.addingTimeInterval(30))
        store.expire(now: start.addingTimeInterval(45))
        try store.submit(task(state: .succeeded), now: start.addingTimeInterval(46))
        #expect(changes.map(\.stale) == [false, true, false, false, true, false])
        #expect(changes.map(\.report.state) == [.running, .running, .running, .waiting, .waiting, .succeeded])
        #expect(store.records.count == 1 && store.records.first?.report.progress == nil)
    }

    @Test func terminalReportsDoNotExpireOrInferOutcomes() throws {
        let store = AgentTaskStore()
        for state in [AgentTaskReport.State.succeeded, .failed, .cancelled] {
            try store.submit(task(state.rawValue, state: state), now: start)
        }
        let final = store.records
        try store.submit(task("active", progress: 100), now: start)
        store.expire(now: start.addingTimeInterval(-1))
        #expect(store.records.first?.stale == true && store.records.first?.report.state == .running)
        store.expire(now: start.addingTimeInterval(90_000))
        #expect(Array(store.records.dropFirst()) == final)
        #expect(store.records.first?.stale == true)
    }

    @Test func sourceScopesAnIDAndRemovalIsExplicit() throws {
        let store = AgentTaskStore()
        try store.submit(task("same", source: "first"), now: start)
        try store.submit(task("same", source: "second"), now: start)
        try store.submit(task("same", source: "first", progress: 75), now: start.addingTimeInterval(1))
        #expect(store.records.map(\.id) == ["first:same", "second:same"])
        try store.remove(source: "first", id: "same")
        #expect(store.records.map(\.id) == ["second:same"])
        #expect(throws: AgentTaskError.notFound) { try store.remove(source: "first", id: "same") }
        #expect(throws: AgentTaskError.identity) { try store.remove(source: "", id: "same") }
        store.clear()
        #expect(store.records.isEmpty)
    }

    @Test func fullStorePreservesLiveJobsAndPrefersRetiringCompletedJobs() throws {
        let store = AgentTaskStore()
        for index in 0..<AgentTaskStore.capacity {
            try store.submit(task(String(index), ttl: index == 0 ? 15 : 300), now: start)
        }
        #expect(throws: AgentTaskError.capacity) { try store.submit(task(), now: start) }
        try store.submit(task("1", state: .succeeded), now: start)
        try store.submit(task("new"), now: start.addingTimeInterval(15))
        #expect(store.records.last?.report.id == "0" && store.records.last?.stale == true)
        #expect(!store.records.contains { $0.report.id == "1" })
        try store.submit(task("newer"), now: start.addingTimeInterval(16))
        #expect(store.records.count == AgentTaskStore.capacity)
        #expect(!store.records.contains { $0.report.id == "0" })
        #expect(store.records.first?.report.id == "newer")
    }
}
