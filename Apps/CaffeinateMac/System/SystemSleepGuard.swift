import Darwin
import Foundation

/// One authorization covers both the change and its inverse. The administrator
/// process runs only this embedded program, never a file in a writable bundle.
/// The unprivileged owner can withdraw the lease but cannot supply commands.
@MainActor
final class SystemSleepGuard {
    private(set) var id: UUID?
    private var process: Process?
    private var lease: Lease?
    private var heartbeat: Task<Void, Never>?
    private var startInProgress = false
    var ended: (() -> Void)?
    var mustRestoreFirst: Bool { id != nil && lease == nil }

    /// A fresh inode for every request prevents an old approval from enabling
    /// a later session. The guard reads metadata only, never the file contents.
    private final class Lease {
        let path: String
        let fd: Int32
        let inode: ino_t

        init(_ id: UUID) throws {
            path = SystemSleepGuard.requestPath(id)
            let file = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw SystemSleepControlError.launchFailed }
            var info = stat()
            guard fstat(file, &info) == 0 else {
                close(file)
                unlink(path)
                throw SystemSleepControlError.launchFailed
            }
            fd = file
            inode = info.st_ino
        }

        deinit { unlink(path); close(fd) }
    }

    nonisolated static func requestPath(_ id: UUID) -> String {
        "/private/tmp/com.caffeinate.sleep.\(id.uuidString)"
    }

    nonisolated static func journalPath(_ id: UUID) -> String {
        "/private/var/db/com.caffeinate.sleep.\(id.uuidString)"
    }

    // The privileged marker is created under a system-owned directory before
    // the first write. Only a confirmed restore retires it. An unreadable
    // marker must not be mistaken for an absent one.
    var hasJournal: Bool {
        guard let id else { return false }
        var info = stat()
        return lstat(Self.journalPath(id), &info) == 0 || errno != ENOENT
    }

    init(previous: UUID?) {
        id = previous
        if let previous { unlink(Self.requestPath(previous)) }
    }

    func prepare() throws {
        guard !hasJournal, lease == nil else { throw SystemSleepControlError.notConfirmed }
        let next = UUID()
        lease = try Lease(next)
        id = next
    }

    func withdraw() {
        heartbeat?.cancel()
        heartbeat = nil
        lease = nil
    }

    func clear() {
        withdraw()
        id = nil
        process = nil
    }

    func enable() async throws {
        guard let id, let inode = lease?.inode else { throw SystemSleepControlError.launchFailed }
        startInProgress = true
        defer { startInProgress = false }
        let task = try Self.launch(.enable(id, inode))
        process = task
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.pulse() == true else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        let deadline = ContinuousClock.now + .seconds(120)
        while task.isRunning && lease != nil && .now < deadline {
            if FileManager.default.fileExists(atPath: Self.journalPath(id) + "/active") { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        withdraw()
        if task.isRunning && !hasJournal { task.terminate() }
        if hasJournal { throw SystemSleepControlError.notConfirmed }
        if !task.isRunning { try Self.checkExit(task) }
        throw SystemSleepControlError.launchFailed
    }

    private func pulse() -> Bool {
        guard let lease, process?.isRunning == true, futimes(lease.fd, nil) == 0 else {
            withdraw()
            if !startInProgress { ended?() }
            return false
        }
        return true
    }

    /// A healthy guard restores without another prompt. The fallback is only
    /// for a previous process or a guard that stopped with its marker intact.
    func restore() async throws {
        withdraw()
        if let process, process.isRunning {
            let deadline = ContinuousClock.now + .seconds(15)
            while process.isRunning && .now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !hasJournal else { throw SystemSleepControlError.notConfirmed }
            return
        }
        let operation: Operation
        if let id {
            // A restarted app may race its predecessor's independent cleanup.
            // Give it time to finish before asking for recovery authorization.
            if process == nil {
                let deadline = ContinuousClock.now + .seconds(15)
                while hasJournal && .now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            guard hasJournal else { return }
            operation = .recover(id)
        } else {
            operation = .legacy
        }
        try await Task.detached { try Self.runRestore(operation) }.value
    }

    func restoreSynchronously() throws {
        withdraw()
        if id != nil {
            // The independent process is already responsible for cleanup.
            // Never block AppKit on an administrator dialog at shutdown.
            let deadline = ContinuousClock.now + .seconds(4)
            while hasJournal && process?.isRunning == true && .now < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard !hasJournal else { throw SystemSleepControlError.notConfirmed }
            return
        }
        throw SystemSleepControlError.notConfirmed
    }

    private enum Operation: Sendable {
        case enable(UUID, ino_t)
        case recover(UUID)
        case legacy
    }

    private nonisolated static func runRestore(_ operation: Operation) throws {
        let task = try launch(operation)
        let deadline = ContinuousClock.now + .seconds(120)
        while task.isRunning && .now < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if task.isRunning {
            task.terminate()
            throw SystemSleepControlError.notConfirmed
        }
        try checkExit(task)
    }

    private nonisolated static func checkExit(_ task: Process) throws {
        guard task.terminationReason == .exit && task.terminationStatus == 0 else {
            if let errors = task.standardError as? Pipe,
               let data = try? errors.fileHandleForReading.read(upToCount: 1024),
               String(decoding: data, as: UTF8.self).contains("(-128)") {
                throw SystemSleepControlError.authorizationCancelled
            }
            throw SystemSleepControlError.executionFailed("guard")
        }
    }

    private nonisolated static func launch(_ operation: Operation) throws -> Process {
        let arguments: String
        switch operation {
        case .enable(let id, let inode):
            arguments = "enable \(id.uuidString) \(getpid()) \(getuid()) \(inode)"
        case .recover(let id): arguments = "recover \(id.uuidString)"
        case .legacy: arguments = "legacy"
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        task.standardInput = FileHandle.nullDevice
        task.arguments = ["-e", authorization, program, arguments]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = Pipe()
        do { try task.run() } catch { throw SystemSleepControlError.launchFailed }
        return task
    }

    nonisolated static let authorization = """
    on run argv
        set bodyText to quoted form of (item 1 of argv)
        set parameters to item 2 of argv
        set commandText to "/usr/bin/lockf -ks -t 3 /private/var/run/com.caffeinate.sleep.lock /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C /bin/sh -c " & bodyText & " guard " & parameters
        do shell script commandText with administrator privileges
    end run
    """

    // A test runs this same control flow without elevation using simulated
    // commands. Production never accepts a script, a path or a mode from IPC.
    nonisolated static let program = #"""
    set -eu
    umask 022
    action=$1
    if [ "$action" = legacy ]; then
        exec /usr/bin/pmset -a disablesleep 0
    fi
    state=/private/var/db/com.caffeinate.sleep.$2
    request=/private/tmp/com.caffeinate.sleep.$2
    read_setting() {
        /usr/sbin/ioreg -rd1 -c IOPMrootDomain | /usr/bin/awk '/"SleepDisabled" = / {print $NF}'
    }
    alive() {
        kill -0 "$owner" 2>/dev/null || return 1
        info=$(/usr/bin/stat -f '%u:%i:%m' "$request" 2>/dev/null) || return 1
        [ "${info%:*}" = "$identity" ] || return 1
        age=$(( $(/bin/date +%s) - ${info##*:} ))
        [ "$age" -ge 0 ] && [ "$age" -lt 12 ] || return 1
        /usr/bin/pmset -g batt | /usr/bin/grep -q "^Now drawing from 'AC Power'"
    }
    restore() {
        trap - EXIT
        trap '' HUP INT TERM
        if [ -d "$state/active" ] && [ "$(read_setting)" = No ]; then
            : # A confirmed enable was already undone, possibly externally.
        else
            for delay in 0 1 2 3 5; do
                [ "$delay" = 0 ] || /bin/sleep "$delay"
                /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1 || continue
                [ "$(read_setting)" = No ] && break
            done
            [ "$(read_setting)" = No ] || exit 1
        fi
        /bin/rmdir "$state/active" 2>/dev/null || :
        /bin/rmdir "$state"
    }
    case "$action" in
        recover) [ ! -d "$state" ] || restore; exit 0 ;;
        enable) owner=$3; identity=$4:$5 ;;
        *) exit 1 ;;
    esac
    alive && [ "$(read_setting)" = No ] || exit 1
    /bin/mkdir "$state"
    if ! alive || [ "$(read_setting)" != No ]; then
        /bin/rmdir "$state"
        exit 1
    fi
    trap 'exit 1' HUP INT TERM
    trap restore EXIT
    /usr/bin/pmset -a disablesleep 1 >/dev/null
    [ "$(read_setting)" = Yes ] || exit 1
    /bin/mkdir "$state/active"
    while alive && [ "$(read_setting)" = Yes ]; do /bin/sleep 1; done
    """#
}
