import Foundation
import Testing

@MainActor
struct LocalControlTests {
    private func isolatedURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "config.jsonc")
    }

    private func request(_ data: Data, at url: URL) async throws -> Data {
        try await Task.detached { try LocalControlClient.request(data, configURL: url) }.value
    }

    @Test func oneRequestPerConnectionWithBoundedBinaryPayloads() async throws {
        let url = isolatedURL()
        var received = 0
        let server = LocalControlServer(configURL: url) { data in
            received += 1
            return data
        }
        try server.start()
        defer { server.stop() }
        for data in [Data(), Data([0, 255, 1]), Data(repeating: 42, count: 256 * 1024)] {
            let response = try await request(data, at: url)
            #expect(data == response)
        }
        await #expect(throws: (any Error).self) {
            _ = try await request(Data(repeating: 0, count: 256 * 1024 + 1), at: url)
        }
        #expect(received == 3)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func addressIsExclusiveAndReusedAfterStop() async throws {
        let url = isolatedURL()
        let first = LocalControlServer(configURL: url) { _ in Data([1]) }
        let other = LocalControlServer(configURL: url) { _ in Data([2]) }
        defer { first.stop(); other.stop() }
        try first.start()
        try first.start()
        #expect(throws: (any Error).self) { try other.start() }
        let reply = try await request(Data([10]), at: url)
        #expect(reply == Data([1]))
        await #expect(throws: (any Error).self) {
            _ = try await request(Data([10]), at: isolatedURL())
        }
        first.stop()
        first.stop()
        try other.start()
        let second = try await request(Data([10]), at: url)
        #expect(second == Data([2]))
    }

    @Test func disablingCLICompletesOnlyTheCurrentRequest() async throws {
        let url = isolatedURL()
        final class Owner {
            weak var server: LocalControlServer?
        }
        let owner = Owner()
        let server = LocalControlServer(configURL: url) { message in
            owner.server?.stop()
            return message
        }
        owner.server = server
        try server.start()
        defer { server.stop() }
        let answer = try await request(Data([42]), at: url)
        #expect(answer == Data([42]))
        await #expect(throws: (any Error).self) {
            _ = try await request(Data([42]), at: url)
        }
    }
}
