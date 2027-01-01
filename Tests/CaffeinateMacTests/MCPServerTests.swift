import Darwin
import Foundation
import Testing

private final class MCPBundleMarker: NSObject {}
private typealias RPCObject = [String: Any]

/// One real caff subprocess per session. Bound reads so a missing response
/// fails the test even if a subprocess is left waiting for its next input.
@MainActor
private final class MCPConversation {
    enum Failure: Error { case timeout, missingFrame, unexpectedFrame }

    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var nextID = 0

    init(_ file: ConfigFile) throws {
        process.executableURL = Bundle(for: MCPBundleMarker.self).bundleURL.deletingLastPathComponent()
            .appending(path: "caff")
        process.arguments = ["--config", file.url.path, "mcp"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func read() async throws -> Data {
        let handle = output.fileHandleForReading
        return try await Task.detached {
            var data = Data()
            while data.count <= 256 * 1024 {
                var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&fd, 1, 5000) > 0 else { throw Failure.timeout }
                let chunk = handle.availableData
                if chunk.isEmpty { return data }
                data.append(chunk)
                if data.last == 10 { return data }
            }
            throw Failure.unexpectedFrame
        }.value
    }

    func send(_ request: RPCObject) throws {
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data([10]))
    }

    func raw(_ line: Data) async throws -> RPCObject {
        let handle = input.fileHandleForWriting
        try await Task.detached { try handle.write(contentsOf: line + Data([10])) }.value
        return try await response()
    }

    private func response() async throws -> RPCObject {
        let frame = try await read()
        guard frame.last == 10, !frame.dropLast().contains(10),
              let message = try JSONSerialization.jsonObject(with: frame) as? RPCObject,
              message["jsonrpc"] as? String == "2.0" else { throw Failure.missingFrame }
        return message
    }

    func request(_ method: String, _ params: RPCObject = [:]) async throws -> RPCObject {
        nextID += 1
        try send(["jsonrpc": "2.0", "method": method, "id": nextID, "params": params])
        let message = try await response()
        guard message["id"] as? Int == nextID else { throw Failure.unexpectedFrame }
        return message
    }

    func initialize(version: String = "2025-11-25") async throws {
        let reply = try await request("initialize", [
            "protocolVersion": version, "capabilities": RPCObject(),
            "clientInfo": ["name": "CaffeinateTests", "version": "1"]
        ])
        let result = try #require(reply["result"] as? RPCObject)
        #expect(result["protocolVersion"] as? String == version)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func tool(_ name: String, _ args: RPCObject = [:], success: Bool = true) async throws -> RPCObject {
        let reply = try await request("tools/call", ["name": "caffeinate_" + name, "arguments": args])
        let result = try #require(reply["result"] as? RPCObject)
        #expect(result["isError"] as? Bool == !success)
        let text = try #require((result["content"] as? [RPCObject])?.first?["text"] as? String)
        #expect(!text.contains("PRIVATE-INPUT"))
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? RPCObject)
        let structured = try #require(result["structuredContent"] as? RPCObject)
        #expect(NSDictionary(dictionary: decoded).isEqual(to: structured))
        #expect(decoded["file"] == nil && decoded["ok"] as? Bool == success)
        return decoded
    }
}

@MainActor
struct MCPServerTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: folder.appending(path: "config.jsonc")) }

    private func configure(enabled: Bool = true) throws {
        let initial = try PowerPreferences.initial(lan: false).updating(["interfaces.mcp": String(enabled)])
        try file.createIfNeeded(initial)
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func disabledServerNeverWritesProtocolOutput() async throws {
        defer { cleanup() }
        try configure(enabled: false)
        let server = try MCPConversation(file)
        defer { server.stop() }
        let output = try await server.read()
        #expect(output.isEmpty)
        server.process.waitUntilExit()
        #expect(server.process.terminationStatus != 0)
    }

    @Test func lifecycleFramingAndNoNotificationSideEffects() async throws {
        defer { cleanup() }
        try configure()
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown() }
        let server = try MCPConversation(file)
        defer { server.stop() }
        let early = try await server.request("tools/call", ["name": "caffeinate_lock"])
        #expect(early["error"] != nil)
        try await server.initialize(version: "2025-06-18")
        try server.send(["jsonrpc": "2.0", "method": "tools/call", "params": ["name": "caffeinate_lock"]])
        let ping = try await server.request("ping")
        #expect(ping["result"] != nil && rig.lockRequests == 0)
        let invalid = try await server.raw(Data("{".utf8))
        #expect((invalid["error"] as? RPCObject)?["code"] as? Int == -32700)
        let oversized = try await server.raw(Data(repeating: 65, count: 262145))
        #expect(oversized["error"] != nil)
        let list = try await server.request("tools/list")
        let tools = try #require((list["result"] as? RPCObject)?["tools"] as? [RPCObject])
        #expect(tools.count == 9)
        #expect(tools.allSatisfy { ($0["inputSchema"] as? RPCObject)?["additionalProperties"] as? Bool == false })
        let bad = try await server.request("tools/call", ["name": "caffeinate_unknown"])
        #expect((bad["error"] as? RPCObject)?["code"] as? Int == -32602)
        let duplicate = try await server.raw(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"caffeinate_lock"}}"#.utf8))
        #expect(duplicate["error"] != nil && rig.lockRequests == 0)
    }

    @Test func configEditsAreScopedGuardedAndRedacted() async throws {
        defer { cleanup() }
        try configure()
        let hidden = WorkDisplayProfile(id: UUID(), serial: 101, name: "PRIVATE-INPUT", width: 1920, height: 1080,
                                        refreshRate: 60, hiDPI: false, rotation: 0, placement: .automatic)
        let initial = try file.saveWorkDisplays([hidden], expectedRevision: file.currentRevision())
        let server = try MCPConversation(file)
        defer { server.stop() }
        try await server.initialize()
        _ = try await server.tool("config_validate")
        let visible = try await server.tool("config_get")
        let values = try #require(visible["values"] as? RPCObject)
        #expect(values.count == 4 && values["interfaces.mcp"] == nil && visible["rules"] == nil)
        #expect(visible["workDisplays"] == nil)
        let change: RPCObject = ["key": "power.keepDisplayAwake", "value": true]
        let preview = try await server.tool("config_preview", change)
        #expect(preview["revision"] as? String == initial.revision)
        #expect((preview["plannedSettings"] as? RPCObject)?["cliEnabled"] == nil)
        #expect(try file.read().data == initial.data)
        _ = try await server.tool("config_apply", change, success: false)
        for key in ["interfaces.mcp", "interfaces.cli", "power.autoRevertOnBattery", "network.lan.enabled",
                    "network.relay.enabled", "automation"] {
            _ = try await server.tool("config_apply", ["key": key, "value": false, "revision": initial.revision], success: false)
        }
        _ = try await server.tool("config_preview", ["key": "clamshell.strategy", "value": "hybrid"], success: false)
        _ = try await server.tool("config_preview", ["key": "power.keepAwake", "value": 1], success: false)
        _ = try await server.tool("config_validate", ["file": "PRIVATE-INPUT"], success: false)
        let commit = change.merging(["revision": initial.revision]) { $1 }
        _ = try await server.tool("config_apply", commit)
        #expect(try file.read().values["power.keepDisplayAwake"] == "true")
        _ = try await server.tool("config_apply", commit, success: false)
    }

    @Test func runtimeCommandsAndLiveDisable() async throws {
        defer { cleanup() }
        try configure()
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown() }
        let server = try MCPConversation(file)
        defer { server.stop() }
        try await server.initialize()
        _ = try await server.tool("status")
        _ = try await server.tool("explain")
        _ = try await server.tool("awake", ["minutes": true], success: false)
        _ = try await server.tool("awake", ["minutes": 2.5], success: false)
        #expect(rig.app.expiresAt == nil)
        _ = try await server.tool("awake", ["minutes": 30])
        #expect(rig.app.expiresAt != nil)
        _ = try await server.tool("cancel_timer")
        #expect(rig.app.expiresAt == nil)
        let result = try await server.tool("lock")
        #expect(result["result"] as? String == "lockPending" && rig.lockRequests == 1)
        let revision = try file.currentRevision()
        try file.update(["interfaces.mcp": "false"], expectedRevision: revision)
        let disabled = try await server.request("tools/call", ["name": "caffeinate_lock"])
        #expect(disabled["error"] != nil && rig.lockRequests == 1)
        let eof = try await server.read()
        #expect(eof.isEmpty)
    }

    @Test func explanationsReflectCurrentRuleSourcesTimerAndBattery() async throws {
        defer { cleanup() }
        try configure()
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown() }
        let rule = AutomationRule(id: "shield", enabled: true, priority: 10, when: .init(locked: true),
                                  set: .init(mode: "clamshellShield", keepDisplayAwake: false))
        rig.app.setAwakeMode(.off)
        try rig.app.saveAutomationRules([rule], expectedRevision: file.currentRevision())
        rig.send(ac: true, locked: true)
        let server = try MCPConversation(file)
        defer { server.stop() }
        try await server.initialize()
        let first = try await server.tool("explain")
        let current = try #require(first["status"] as? RPCObject)
        #expect(current["source"] as? String == "rule" && current["configuredMode"] as? String == "off")
        #expect(current["matchedRuleIDs"] as? [String] == ["shield"])
        #expect(current["ruleSources"] as? [String: String] == ["mode": "shield", "keepDisplayAwake": "shield"])
        _ = try await server.tool("awake", ["minutes": 25])
        rig.send(ac: false, locked: true)
        let second = try await server.tool("explain")
        let timed = try #require(second["status"] as? RPCObject)
        #expect(timed["source"] as? String == "timer" && timed["virtualDisplay"] as? String == "paused")
        #expect((timed["explanation"] as? [String: String])?["priority"] == "batteryProtection")
        #expect(timed["ruleSources"] as? [String: String] == ["keepDisplayAwake": "shield"])
        rig.app.setCLIEnabled(false)
        _ = try await server.tool("lock", success: false)
        _ = try await server.tool("cancel_timer", success: false)
        _ = try await server.tool("config_get")
        #expect(rig.app.expiresAt != nil && rig.lockRequests == 0)
    }

    @Test func invalidFileClosesAnActiveSessionWithoutExecutingTheRequest() async throws {
        defer { cleanup() }
        try configure()
        let rig = PowerRig(configFile: file)
        defer { rig.app.shutdown() }
        let server = try MCPConversation(file)
        defer { server.stop() }
        try await server.initialize()
        try Data("{".utf8).write(to: file.url, options: .atomic)
        let reply = try await server.request("tools/call", ["name": "caffeinate_lock"])
        #expect(reply["error"] != nil && rig.lockRequests == 0)
        let eof = try await server.read()
        #expect(eof.isEmpty)
    }
}
