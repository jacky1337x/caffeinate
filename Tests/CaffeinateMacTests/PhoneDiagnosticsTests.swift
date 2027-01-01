import Foundation
import Testing

@MainActor
struct PhoneDiagnosticsTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func immediatelyReloadsAndClearsOnlyTheJournal() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PhoneDiagnostics(directory: folder)
        #expect(!log.storageFailed)
        log.record(.launch, .succeeded)
        log.record(.connection, .failed, route: .privateNetwork, reason: .timeout, value: 5)
        let reloaded = PhoneDiagnostics(directory: folder)
        #expect(!reloaded.storageFailed)
        #expect(reloaded.entries == log.entries)
        let unrelated = folder.appendingPathComponent("other")
        try Data([42]).write(to: unrelated)
        #expect(reloaded.clear())
        #expect(reloaded.clear())
        #expect(!reloaded.storageFailed && reloaded.entries.isEmpty && reloaded.omittedCount == 0)
        #expect(try Data(contentsOf: unrelated) == Data([42]))
        #expect(PhoneDiagnostics(directory: folder).entries.isEmpty)
        reloaded.record(.network, .changed)
        #expect(PhoneDiagnostics(directory: folder).entries.map(\.id) == [1])
    }

    @Test func boundedHistoryAndOmissionsSurviveRelaunch() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PhoneDiagnostics(directory: folder)
        for attempt in 1...257 { log.record(.retry, .pending, value: attempt) }
        let restored = PhoneDiagnostics(directory: folder)
        #expect(restored.entries.count == 250 && restored.omittedCount == 7)
        #expect(restored.entries.first?.value == 8)
        #expect(restored.entries.last?.value == 257)
        restored.record(.sync, .succeeded)
        #expect(restored.entries.last?.id == 258)
        #expect(restored.omittedCount == 8)
    }

    @Test func expirationOnLaunchAndExportWithoutNewEvents() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var now = start
        let log = PhoneDiagnostics(directory: folder, now: { now })
        log.record(.pairing, .failed, reason: .invalidCode)
        now.addTimeInterval(86_400)
        log.record(.launch, .started)
        now = start.addingTimeInterval(7 * 86_400 + 1)
        let restored = PhoneDiagnostics(directory: folder, now: { now })
        #expect(restored.entries.map(\.event) == [.launch] && restored.omittedCount == 1)
        now.addTimeInterval(86_400)
        let data = try restored.report()
        #expect(restored.entries.isEmpty && restored.omittedCount == 2)
        #expect(!String(decoding: data, as: UTF8.self).contains("launch"))
        let fresh = PhoneDiagnostics(directory: folder, now: { now })
        #expect(fresh.entries.isEmpty && fresh.omittedCount == 2)
    }

    @Test func exportUsesTypedFieldsAndIgnoresUnexpectedPrivateData() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = PhoneDiagnostics(directory: folder)
        log.record(.connection, .failed, route: .relay, reason: .authentication, value: 2)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var records = try #require(saved["entries"] as? [[String: Any]])
        records[0]["error"] = "caffeinate://pair?p=PRIVATE"
        records[0]["server"] = "Private Mac at 192.0.2.4"
        saved["entries"] = records
        saved["token"] = "TEST_PUSH_TOKEN"
        try JSONSerialization.data(withJSONObject: saved).write(to: file)

        let restored = PhoneDiagnostics(directory: folder)
        let data = try restored.report()
        let report = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(report.keys) == ["schemaVersion", "generatedAt", "appVersion", "build", "osVersion",
                                     "storageFailed", "omittedCount", "entries"])
        let entry = try #require((report["entries"] as? [[String: Any]])?.first)
        #expect(Set(entry.keys) == ["id", "date", "event", "outcome", "route", "reason", "value"])
        #expect(entry["reason"] as? String == "authentication")
        #expect(entry["route"] as? String == "relay")
        #expect((entry["date"] as? String)?.hasSuffix("Z") == true)
        for privateText in ["caffeinate://", "PRIVATE", "Private Mac", "192.0.2.4", "TEST_PUSH_TOKEN"] {
            #expect(!String(decoding: data, as: UTF8.self).contains(privateText))
        }
    }

    @Test func corruptHistoryIsNeverReturnedAsLogText() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        PhoneDiagnostics(directory: folder).record(.background, .started)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let invalid = Data("Secret from an invalid file".utf8)
        try invalid.write(to: file)
        let log = PhoneDiagnostics(directory: folder)
        #expect(log.storageFailed && log.entries.isEmpty)
        log.record(.camera, .unavailable, reason: .cameraUnavailable)
        #expect(log.entries.count == 1 && log.storageFailed)
        #expect(try Data(contentsOf: file) == invalid)
        #expect(!String(decoding: try log.report(), as: UTF8.self).contains("Secret"))
        log.clear()
        #expect(!log.storageFailed && PhoneDiagnostics(directory: folder).entries.isEmpty)
        log.record(.foreground, .succeeded)
        #expect(PhoneDiagnostics(directory: folder).entries.map(\.event) == [.foreground])
    }

    @Test func failedClearKeepsHistoryAndOmissionsUntilSuccessfulRetry() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let log = PhoneDiagnostics(directory: folder, now: { now })
        log.record(.launch, .started)
        now.addTimeInterval(8 * 86_400)
        log.record(.network, .unavailable, reason: .offline)
        let before = log.entries
        #expect(before.count == 1 && log.omittedCount == 1)
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let saved = folder.appendingPathComponent("original")
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let unrelated = file.appendingPathComponent("keep")
        try Data([42]).write(to: unrelated)
        #expect(!log.clear())
        #expect(log.storageFailed)
        #expect(log.entries == before && log.omittedCount == 1)
        #expect(String(decoding: try log.report(), as: UTF8.self).contains("offline"))
        #expect(try Data(contentsOf: unrelated) == Data([42]))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)
        #expect(log.clear())
        #expect(!log.storageFailed && log.entries.isEmpty && log.omittedCount == 0)
        #expect(PhoneDiagnostics(directory: folder, now: { now }).entries.isEmpty)
    }

    @Test func memoryOnlyClearSucceeds() {
        let log = PhoneDiagnostics()
        log.record(.launch, .started)
        #expect(log.clear())
        #expect(log.entries.isEmpty && !log.storageFailed)
    }

    @Test func unavailableDirectoryStillAllowsInMemoryExport() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: folder)
        let log = PhoneDiagnostics(directory: folder)
        log.record(.pairing, .failed, reason: .invalidCode)
        #expect(log.storageFailed && log.entries.count == 1)
        let report = try #require(try JSONSerialization.jsonObject(with: log.report()) as? [String: Any])
        #expect(report["storageFailed"] as? Bool == true)
        #expect(try Data(contentsOf: folder) == Data([1]))
    }
}
