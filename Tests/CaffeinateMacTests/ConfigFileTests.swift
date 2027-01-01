import Darwin
import Foundation
import Testing

struct ConfigFileTests {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func temporaryFile(_ test: (ConfigFile, ConfigDocument) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let example = try Data(contentsOf: root.appending(path: "docs/examples/config.jsonc"))
        try test(ConfigFile(url: dir.appending(path: "config.jsonc")), ConfigDocument(data: example))
    }

    @Test func initializeAndEditPreserveOriginalBytes() throws {
        try temporaryFile { file, original in
            #expect(throws: ConfigFileError.missing) { try file.read() }
            #expect(!FileManager.default.fileExists(atPath: file.url.deletingLastPathComponent().path))
            try file.createIfNeeded(original)
            let changed = try file.update(["power.keepDisplayAwake": "true"], expectedRevision: original.revision)
            #expect(changed.revision != original.revision)
            #expect(try file.readLastGood().data == changed.data)
            #expect(try file.createIfNeeded(original).data == changed.data)
            #expect(try file.rollbackCandidate().data == original.data)
            #expect(try file.rollback(expectedRevision: changed.revision).data == original.data)
            #expect(try file.read().data == original.data)
            #expect(try file.rollbackCandidate().data == changed.data)
        }
    }

    @Test func staleWritersCannotOverwriteEvenFormattingChanges() throws {
        try temporaryFile { file, original in
            try file.createIfNeeded(original)
            let edited = try ConfigDocument(data: Data("// editor\n".utf8) + original.data)
            try edited.data.write(to: file.url, options: .atomic)
            #expect(throws: ConfigFileError.conflict) { try file.accept(original) }
            #expect(throws: ConfigFileError.conflict) {
                try file.update(["power.keepAwake": "false"], expectedRevision: original.revision)
            }
            #expect(throws: ConfigFileError.conflict) { try file.rollback(expectedRevision: original.revision) }
            #expect(try file.read().data == edited.data)
            #expect(try file.rollbackCandidate().data == original.data)
            try file.accept(edited)
            try file.accept(edited)
            #expect(try file.readLastGood().data == edited.data)
            #expect(try Data(contentsOf: file.backupURL) == original.data)
        }
    }

    @Test func damagedInputIsRestoredOnlyOnExplicitRollback() throws {
        try temporaryFile { file, original in
            try file.createIfNeeded(original)
            let latest = try file.update(["network.lan.enabled": "false"], expectedRevision: original.revision)
            let broken = Data("{".utf8)
            try broken.write(to: file.url)
            #expect(throws: ConfigIssue.self) { try file.createIfNeeded(original) }
            let revision = try file.currentRevision()
            #expect(throws: ConfigIssue.self) { try file.update(["power.keepAwake": "false"], expectedRevision: revision) }
            #expect(try Data(contentsOf: file.url) == broken)
            #expect(try file.rollbackCandidate().data == latest.data)
            try file.rollback(expectedRevision: revision)
            #expect(try file.read().data == latest.data)
            #expect(try Data(contentsOf: file.backupURL) == original.data)
            try broken.write(to: file.backupURL)
            #expect(throws: ConfigFileError.noBackup) { try file.rollback(expectedRevision: latest.revision) }
            #expect(try file.read().data == latest.data)
        }
    }

    @Test func anotherWriterCannotQueueAStaleEdit() throws {
        try temporaryFile { file, original in
            try file.createIfNeeded(original)
            let lockURL = file.url.deletingLastPathComponent().appending(path: ".config.jsonc.lock")
            let lock = open(lockURL.path, O_RDWR)
            try #require(lock >= 0)
            defer { close(lock) }
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: ConfigFileError.conflict) {
                try file.update(["power.keepAwake": "false"], expectedRevision: original.revision)
            }
            #expect(try file.read().data == original.data)
            #expect(throws: ConfigFileError.noBackup) { try file.rollbackCandidate() }
        }
    }

    @Test func unsafeBackupDoesNotReplacePrimary() throws {
        try temporaryFile { file, original in
            try file.createIfNeeded(original)
            try FileManager.default.createSymbolicLink(at: file.backupURL, withDestinationURL: file.url)
            #expect(throws: ConfigFileError.unsafePath) {
                try file.update(["power.keepAwake": "false"], expectedRevision: original.revision)
            }
            #expect(try file.readLastGood().data == original.data)
            #expect(try file.read().data == original.data)
            try FileManager.default.removeItem(at: file.url)
            try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: file.lastGoodURL)
            #expect(throws: ConfigFileError.unsafePath) { try file.createIfNeeded(original) }
            #expect(throws: ConfigFileError.unsafePath) { try file.read() }
        }
    }

    @Test func oversizedFileIsRejectedBeforeParsing() throws {
        try temporaryFile { file, original in
            try file.createIfNeeded(original)
            try Data(repeating: 32, count: 1_048_577).write(to: file.url)
            #expect(throws: ConfigFileError.tooLarge) { try file.read() }
            #expect(throws: ConfigFileError.tooLarge) { try file.currentRevision() }
            #expect(try file.readLastGood().data == original.data)
        }
    }
}
