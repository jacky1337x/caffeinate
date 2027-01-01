#if os(macOS)
import Darwin
import Foundation
import XCTest

/// Own the test child until waitpid reaps it. Foundation.Process reaps on its
/// own, so a delayed kill(processIdentifier, ...) could signal a reused PID.
actor RelayFixture {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private let pid: pid_t
    private let output: FileHandle
    private let token: String
    private var reaped = false
    private var shutdown: Task<Void, any Error>?

    init(executable: String, arguments: [String], token: String) throws {
        func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }

        // An unlinked file allows short or split readiness writes and stderr
        // diagnostics without a blocked pipe reader or inherited XCTest output.
        guard let temporary = tmpfile() else { throw Failure("Cannot create relay output file (errno \(errno))") }
        defer { fclose(temporary) }
        let fd = dup(fileno(temporary))
        guard fd >= 0 else { throw Failure("Cannot duplicate relay output descriptor (errno \(errno))") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, fd, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, fd, STDERR_FILENO))

        // Do not inherit a test runner's blocked or ignored SIGTERM.
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        sigaddset(&mask, SIGTERM)
        try check(posix_spawnattr_setsigdefault(&attributes, &mask))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT |
            POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var env = [strdup("CAFFEINATE_RELAY_TOKEN=" + token), nil]
        defer { (argv + env).forEach { free($0) } }
        var child: pid_t = 0
        try check(posix_spawn(&child, executable, &actions, &attributes, &argv, &env))
        self.pid = child
        self.output = file
        self.token = token
    }

    private func transcript() -> String {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = pread(output.fileDescriptor, &bytes, bytes.count, 0)
        guard count > 0 else { return "" }
        return String(decoding: bytes.prefix(count), as: UTF8.self)
            .replacingOccurrences(of: token, with: "<redacted>")
    }

    private func failure(_ reason: String) -> Failure {
        let text = transcript().trimmingCharacters(in: .whitespacesAndNewlines)
        return Failure("Relay PID \(pid): \(reason). Output: \(text.isEmpty ? "<none>" : text)")
    }

    private func pollExit() throws -> Int32? {
        guard !reaped else { throw failure("child has already been reaped") }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == 0 || (result < 0 && errno == EINTR) { return nil }
        reaped = true
        guard result == pid else { throw failure("waitpid failed (errno \(errno))") }
        return status
    }

    private func outcome(_ status: Int32) -> String {
        let signal = status & 0x7f
        return signal == 0 ? "exit code \(status >> 8)" : "signal \(signal)"
    }

    func ready(port: UInt16, timeout: Duration = .seconds(5)) async throws -> UInt16 {
        let deadline = ContinuousClock.now + timeout
        let prefix = "listening 127.0.0.1:"
        while true {
            if let status = try pollExit() { throw failure("exited before readiness (\(outcome(status)))") }
            let text = transcript()
            for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropLast() where line.hasPrefix(prefix) {
                guard let actual = UInt16(line.dropFirst(prefix.count)), actual != 0, port == 0 || port == actual else {
                    throw failure("invalid listening port, requested \(port)")
                }
                return actual
            }
            guard ContinuousClock.now < deadline else { throw failure("no listening address within \(timeout)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func signalAndWait(_ signal: Int32, for timeout: Duration) async throws -> Int32? {
        // Only this actor reaps this child. A child exiting between the poll
        // and kill stays waitable, so the PID cannot be reassigned.
        if let status = try pollExit() {
            if signal == SIGTERM { throw failure("unexpected early exit (\(outcome(status)))") }
            return status
        }
        guard pid > 1, kill(pid, signal) == 0 || errno == ESRCH else {
            throw failure("signal \(signal) failed (errno \(errno))")
        }
        let deadline = ContinuousClock.now + timeout
        while true {
            if let status = try pollExit() { return status }
            guard ContinuousClock.now < deadline else { return nil }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func terminate(grace: Duration) async throws {
        if let status = try await signalAndWait(SIGTERM, for: grace) {
            // The Node/workerd launcher can translate our SIGTERM to exit 143.
            guard status == SIGTERM || status == 0 || status == (128 + SIGTERM) << 8 else {
                throw failure("unexpected shutdown (\(outcome(status)))")
            }
            return
        }
        guard try await signalAndWait(SIGKILL, for: .seconds(2)) != nil else {
            throw failure("still running after SIGTERM and SIGKILL")
        }
        throw failure("SIGTERM timed out after \(grace), required SIGKILL")
    }

    func stop(grace: Duration = .seconds(3)) async throws {
        guard !reaped else { return }
        // Explicit restart and XCTest teardown share one cleanup, even if
        // the test task is cancelled while waiting for the child to exit.
        if let shutdown { return try await shutdown.value }
        let task = Task { try await terminate(grace: grace) }
        shutdown = task
        try await task.value
    }
}

final class RelayFixtureTests: XCTestCase {
    func testBoundsUncooperativeShutdown() async throws {
        let script = """
            trap '' TERM
            printf 'listening 127.'
            /bin/sleep 0.05
            printf '0.0.1:4444\\n'
            exec /bin/sleep 20
            """
        let child = try RelayFixture(executable: "/bin/sh", arguments: ["-c", script], token: UUID().uuidString)
        addTeardownBlock { try await child.stop() }
        let port = try await child.ready(port: 4444)
        XCTAssertEqual(port, 4444)
        do {
            try await child.stop(grace: .milliseconds(100))
            XCTFail("Forced cleanup must report the SIGTERM timeout")
        } catch let error as RelayFixture.Failure {
            XCTAssertTrue(error.description.contains("required SIGKILL"), error.description)
        }
        try await child.stop()
    }

    func testReportsEarlyExitWithoutToken() async throws {
        let token = UUID().uuidString
        let child = try RelayFixture(executable: "/bin/sh",
                                     arguments: ["-c", "echo start-failure $CAFFEINATE_RELAY_TOKEN >&2; exit 7"],
                                     token: token)
        addTeardownBlock { try await child.stop() }
        do {
            _ = try await child.ready(port: 0)
            XCTFail("Early exit must fail startup")
        } catch let error as RelayFixture.Failure {
            XCTAssertTrue(error.description.contains("exit code 7"))
            XCTAssertTrue(error.description.contains("start-failure"))
            XCTAssertFalse(error.description.contains(token))
        }
    }

    func testStartupTimeoutAndCancelledCleanup() async throws {
        let child = try RelayFixture(executable: "/bin/sleep", arguments: ["20"], token: UUID().uuidString)
        addTeardownBlock { try await child.stop() }
        do {
            _ = try await child.ready(port: 0, timeout: .milliseconds(100))
            XCTFail("A silent child must fail readiness")
        } catch let error as RelayFixture.Failure {
            XCTAssertTrue(error.description.contains("no listening address"), error.description)
        }
        let cleanup = Task { try await child.stop() }
        cleanup.cancel()
        try await cleanup.value
    }
}
#endif
