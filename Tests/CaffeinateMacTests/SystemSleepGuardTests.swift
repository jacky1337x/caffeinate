import Darwin
import Foundation
import Testing

/// Run only a rewritten copy in an empty working directory. The authorization
/// wrapper, production lease and real power tools are never used here.
private final class GuardFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let id = UUID().uuidString
    let owner = Process()
    private var inode: ino_t = 0

    var lease: URL { root.appendingPathComponent("lease." + id) }
    var journal: URL { root.appendingPathComponent("journal." + id) }
    var hasJournal: Bool { FileManager.default.fileExists(atPath: journal.path) }
    var active: Bool { FileManager.default.fileExists(atPath: journal.appendingPathComponent("active").path) }

    private static let power = #"""
    set -eu
    case "$*" in
        "-g batt")
            read -r source < source
            echo "Now drawing from '$source Power'" ;;
        "-a disablesleep 1")
            echo 1 >> writes
            if [ -f fail-after-write ]; then echo Yes > setting; exit 1; fi
            echo Yes > setting ;;
        "-a disablesleep 0")
            echo 0 >> writes
            read -r failures < failures
            if [ "$failures" -gt 0 ]; then
                echo "$((failures - 1))" > failures
                exit 1
            fi
            echo No > setting ;;
        *) exit 2 ;;
    esac
    """#
    private static let registry = #"""
    set -eu
    if [ -f external-change ] && [ -d journal.* ]; then echo Yes > setting; fi
    read -r value < setting
    if [ "$value" != unknown ]; then echo '"SleepDisabled" = ' "$value"; fi
    """#

    init() throws {
        try #require(getuid() != 0 && geteuid() == getuid())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try write("power", Self.power)
        try write("registry", Self.registry)
        try write("source", "AC")
        try write("setting", "No")
        try write("failures", "0")
        try write("writes", "")
        try Data().write(to: lease)
        var info = stat()
        try #require(stat(lease.path, &info) == 0)
        inode = info.st_ino
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["60"]
        try owner.run()
    }

    deinit {
        if owner.isRunning { owner.terminate() }
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ file: String, _ value: String) throws {
        try (value + "\n").write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    func read(_ file: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func launch(_ action: String = "enable") throws -> Process {
        let body = SystemSleepGuard.program
            .replacingOccurrences(of: "/private/var/db/com.caffeinate.sleep.", with: "./journal.")
            .replacingOccurrences(of: "/private/tmp/com.caffeinate.sleep.", with: "./lease.")
            .replacingOccurrences(of: "/usr/bin/pmset", with: "/bin/sh ./power")
            .replacingOccurrences(of: "/usr/sbin/ioreg", with: "/bin/sh ./registry")
            .replacingOccurrences(of: "/bin/sleep", with: "pause_mock")
        let script = "pause_mock() { /bin/sleep 0.03; }\n" + body
        let all = (script + Self.power + Self.registry).lowercased()
        let allowed = ["/bin/sh", "/bin/sleep", "/bin/mkdir", "/bin/rmdir", "/dev/null",
                       "/usr/bin/stat", "/usr/bin/grep", "/usr/bin/awk", "/bin/date"]
        for match in all.matches(of: /[\s("=><]((?:\/[a-z0-9._-]+)+)/) {
            try #require(allowed.contains(String(match.1)))
        }
        for forbidden in ["pmset", "ioreg", "/private/", "osascript", "administrator", "sudo", "do shell script",
                          "authorization", "launchctl", "lockf", "setuid"] {
            try #require(!all.contains(forbidden))
        }
        try #require(geteuid() == getuid() && getuid() != 0)
        try #require(owner.processIdentifier > 0)
        let child = Process()
        child.currentDirectoryURL = root
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.environment = ["PATH": "/nonexistent", "LC_ALL": "C"]
        var args = ["-c", script, "guard", action]
        if action != "legacy" { args.append(id) }
        if action == "enable" { args += [String(owner.processIdentifier), String(getuid()), String(inode)] }
        child.arguments = args
        child.standardInput = FileHandle.nullDevice
        try child.run()
        return child
    }

    func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func result(_ task: Process) async throws -> Int32 {
        try await until { !task.isRunning }
        try #require(task.terminationReason == .exit)
        return task.terminationStatus
    }

    enum Change: CaseIterable { case ownerExit, expired, withdrawn, replaced, battery }
    func apply(_ change: Change) async throws {
        switch change {
        case .ownerExit:
            owner.terminate()
            try await until { !self.owner.isRunning }
        case .expired:
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                                  ofItemAtPath: lease.path)
        case .withdrawn:
            try FileManager.default.removeItem(at: lease)
        case .replaced:
            try FileManager.default.moveItem(at: lease, to: root.appendingPathComponent("old"))
            try Data().write(to: lease)
        case .battery: try write("source", "Battery")
        }
    }
}

@Suite(.serialized)
struct SystemSleepGuardTests {
    @Test(arguments: GuardFixture.Change.allCases)
    private func restoresAfterLosingTheOwnerLeaseOrPower(_ change: GuardFixture.Change) async throws {
        let fixture = try GuardFixture()
        let guardTask = try fixture.launch()
        try await fixture.until { fixture.active || !guardTask.isRunning }
        try #require(fixture.active)
        #expect(try fixture.read("setting") == "Yes")
        try await fixture.apply(change)
        #expect(try await fixture.result(guardTask) == 0)
        #expect(try fixture.read("writes") == "1\n0")
        #expect(try fixture.read("setting") == "No")
        #expect(!fixture.hasJournal)
    }

    @Test(arguments: GuardFixture.Change.allCases)
    private func lateApprovalCannotEnableAStaleRequest(_ change: GuardFixture.Change) async throws {
        let fixture = try GuardFixture()
        try await fixture.apply(change)
        #expect(try await fixture.result(fixture.launch()) != 0)
        #expect(try fixture.read("writes").isEmpty)
        #expect(try fixture.read("setting") == "No")
        #expect(!fixture.hasJournal)
    }

    @Test(arguments: ["Yes", "unknown"])
    func leavesPreexistingOrUnreadableSettingsAlone(_ original: String) async throws {
        let fixture = try GuardFixture()
        try fixture.write("setting", original)
        #expect(try await fixture.result(fixture.launch()) != 0)
        #expect(try fixture.read("writes").isEmpty)
        #expect(try fixture.read("setting") == original)
        #expect(!fixture.hasJournal)
    }

    @Test func retriesAnUnsuccessfulRestore() async throws {
        let fixture = try GuardFixture()
        try fixture.write("failures", "1")
        let task = try fixture.launch()
        try await fixture.until { fixture.active }
        try await fixture.apply(.battery)
        #expect(try await fixture.result(task) == 0)
        #expect(try fixture.read("writes") == "1\n0\n0")
        #expect(try fixture.read("setting") == "No")
        #expect(!fixture.hasJournal)
    }

    @Test func aFailedEnableThatAlreadyChangedTheSettingIsRolledBack() async throws {
        let fixture = try GuardFixture()
        try fixture.write("fail-after-write", "")
        #expect(try await fixture.result(fixture.launch()) != 0)
        #expect(try fixture.read("writes") == "1\n0")
        #expect(try fixture.read("setting") == "No")
        #expect(!fixture.hasJournal)
    }

    @Test func terminationSignalRunsTheRestoreHandler() async throws {
        let fixture = try GuardFixture()
        let task = try fixture.launch()
        try await fixture.until { fixture.active }
        task.terminate()
        #expect(try await fixture.result(task) != 0)
        #expect(try fixture.read("writes") == "1\n0")
        #expect(try fixture.read("setting") == "No")
        #expect(!fixture.hasJournal)
    }

    @Test func rechecksTheSettingBeforeTakingOwnership() async throws {
        let fixture = try GuardFixture()
        try fixture.write("external-change", "")
        #expect(try await fixture.result(fixture.launch()) != 0)
        #expect(try fixture.read("writes").isEmpty)
        #expect(try fixture.read("setting") == "Yes")
        #expect(!fixture.hasJournal)
    }

    @Test func anExternalRestoreRetiresTheMarkerWithoutAnotherWrite() async throws {
        let fixture = try GuardFixture()
        let task = try fixture.launch()
        try await fixture.until { fixture.active }
        try fixture.write("setting", "No")
        #expect(try await fixture.result(task) == 0)
        #expect(try fixture.read("writes") == "1")
        #expect(!fixture.hasJournal)
    }

    @Test func failedRestoresKeepTheJournalForExplicitRecovery() async throws {
        let fixture = try GuardFixture()
        try fixture.write("failures", "100")
        let task = try fixture.launch()
        try await fixture.until { fixture.active }
        try await fixture.apply(.withdrawn)
        #expect(try await fixture.result(task) != 0)
        #expect(fixture.active)
        #expect(try fixture.read("setting") == "Yes")
        let failed = try fixture.read("writes")
        #expect(failed == "1\n0\n0\n0\n0\n0")
        try fixture.write("failures", "0")
        #expect(try await fixture.result(fixture.launch("recover")) == 0)
        #expect(!fixture.hasJournal)
        #expect(try fixture.read("setting") == "No")
        #expect(try await fixture.result(fixture.launch("recover")) == 0)
        #expect(try fixture.read("writes") == failed + "\n0")
    }

    @Test func legacyRestoreDoesNotNeedAnIdentifier() async throws {
        let fixture = try GuardFixture()
        try fixture.write("setting", "Yes")
        #expect(try await fixture.result(fixture.launch("legacy")) == 0)
        #expect(try fixture.read("setting") == "No")
        #expect(try fixture.read("writes") == "0")
    }
}
