import Foundation
import Testing

/// Exercise Foundation's XPC serialization and signature checks without a
/// registered Mach service, a login item, or any real power operations.
@MainActor
struct SessionTransportTests {
    private let listener = NSXPCListener.anonymous()
    private let other = "identifier \"com.caffeinate.unrelated-test-process\""

    @Test func successfulQuitReplyArrivesEvenIfServiceStopsImmediatelyAfterSending() async throws {
        @MainActor final class Owner {
            weak var running: SessionListener?
        }
        let owner = Owner()
        let requirement = try SessionPeer.currentRequirement()
        let server = SessionListener(listener: listener, requirement: requirement, onReplySent: { _ in
            owner.running?.stop()
            owner.running = nil
        }) { $0 }
        owner.running = server
        server.start()
        defer { server.stop() }
        let client = SessionConnection(endpoint: listener.endpoint, requirement: requirement)
        defer { client.invalidate() }
        let result = try await client.send(Data([1]), timeout: .seconds(3))
        #expect(result == Data([1]))
        try await wait { owner.running == nil }
        await #expect(throws: SessionTransportError.disconnected) {
            try await client.send(Data([2]), timeout: .seconds(3))
        }
    }

    @Test func aNewUIReadsTheSameServiceAfterDisconnecting() async throws {
        let requirement = try SessionPeer.currentRequirement()
        var calls = [Data]()
        var drained = [Data]()
        let server = SessionListener(listener: listener, requirement: requirement,
                                     onReplySent: { drained.append($0) }) { data in
            calls.append(data)
            return Data([UInt8(calls.count)])
        }
        server.start()
        defer { server.stop() }
        let first = SessionConnection(endpoint: listener.endpoint, requirement: requirement)
        let a = try await first.send(Data([10]), timeout: .seconds(3))
        #expect(a == Data([1]))
        try await wait { drained == [a] }
        first.invalidate()
        await #expect(throws: SessionTransportError.disconnected) {
            try await first.send(Data([20]), timeout: .seconds(3))
        }

        let second = SessionConnection(endpoint: listener.endpoint, requirement: requirement)
        defer { second.invalidate() }
        let b = try await second.send(Data([30]), timeout: .seconds(3))
        try await wait { drained == [a, b] }
        #expect(b == Data([2]))
        #expect(calls == [Data([10]), Data([30])])
    }

    @Test(arguments: [true, false])
    func requirementMismatchOnEitherEndPreventsCommandDispatch(rejectClient: Bool) async throws {
        let requirement = try SessionPeer.currentRequirement()
        var calls = 0
        let server = SessionListener(listener: listener, requirement: rejectClient ? other : requirement) { data in
            calls += 1
            return data
        }
        server.start()
        defer { server.stop() }
        let client = SessionConnection(endpoint: listener.endpoint, requirement: rejectClient ? requirement : other)
        defer { client.invalidate() }
        await #expect(throws: SessionTransportError.disconnected) {
            try await client.send(Data([1]), timeout: .seconds(3))
        }
        #expect(calls == 0)
    }

    @Test func validatesPeerIdentityBeforeOpeningAConnection() throws {
        let url = try #require(Bundle.main.executableURL)
        #expect(throws: SessionTransportError.identity) {
            try SessionPeer.requirement(for: url, identifier: "com.caffeinate.unrelated-test-process")
        }
        #expect(throws: SessionTransportError.identity) {
            try SessionPeer.requirement(for: url.appending(path: "missing"), identifier: "com.caffeinate.mac")
        }
    }

    @Test func oversizedInputsAndOutputsAreRefused() async throws {
        let requirement = try SessionPeer.currentRequirement()
        var calls = 0
        let server = SessionListener(listener: listener, requirement: requirement) { data in
            calls += 1
            return Data(count: SessionPeer.replyLimit + (data.isEmpty ? 1 : 0))
        }
        server.start()
        defer { server.stop() }
        let client = SessionConnection(endpoint: listener.endpoint, requirement: requirement)
        defer { client.invalidate() }
        await #expect(throws: SessionTransportError.messageTooLarge) {
            try await client.send(Data(count: SessionPeer.requestLimit + 1), timeout: .seconds(3))
        }
        #expect(calls == 0)
        let limit = try await client.send(Data(count: SessionPeer.requestLimit), timeout: .seconds(3))
        #expect(limit.count == SessionPeer.replyLimit && calls == 1)
        await #expect(throws: SessionTransportError.messageTooLarge) {
            try await client.send(Data(), timeout: .seconds(3))
        }
        #expect(calls == 2)
    }

    @Test(arguments: [true, false])
    func timeoutOrDisconnectReleasesEveryWaiterAndNeverReplays(timeOut: Bool) async throws {
        let requirement = try SessionPeer.currentRequirement()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var calls = 0
        var finished = 0
        let server = SessionListener(listener: listener, requirement: requirement) { data in
            calls += 1
            for await _ in gate {}
            finished += 1
            return data
        }
        server.start()
        defer { server.stop() }
        let client = SessionConnection(endpoint: listener.endpoint, requirement: requirement)
        defer { client.invalidate() }
        let first = Task { try await client.send(Data([1]), timeout: .seconds(5)) }
        try await wait { calls == 1 }
        let second = Task { try await client.send(Data([2]), timeout: timeOut ? .milliseconds(250) : .seconds(5)) }
        try await wait { calls == 2 }
        if !timeOut { server.stop() }
        let expected = timeOut ? SessionTransportError.timedOut : .disconnected
        await #expect(throws: expected) { try await first.value }
        await #expect(throws: expected) { try await second.value }
        release.finish()
        try await wait { finished == 2 }
        await #expect(throws: SessionTransportError.disconnected) {
            try await client.send(Data([3]), timeout: .seconds(3))
        }
        #expect(calls == 2)
    }

    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready() && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }
}
