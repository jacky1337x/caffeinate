import Darwin
import Foundation

/// A single local MCP session. Stdout carries only newline-delimited JSON-RPC.
/// Each tool translates to one fixed CLI operation, never a shell command.
enum MCPServer {
    private typealias Object = [String: Any]
    private static let maxBytes = 256 * 1024
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private struct Disabled: LocalizedError {
        var errorDescription: String? { String(localized: "MCP is disabled or the configuration is invalid.") }
    }

    static func run(file: ConfigFile) throws {
        guard enabled(file) != nil else { throw Disabled() }
        var session = Session(file: file)
        var bytes = [UInt8](repeating: 0, count: 8192)
        var line = Data()
        var oversized = false
        while true {
            let length = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
            if length < 0 && errno == EINTR { continue }
            guard length > 0 else { return }
            for byte in bytes.prefix(length) {
                if byte == 0x0A {
                    try autoreleasepool {
                        if oversized {
                            try send(error(NSNull(), -32600, "Message exceeds 256 KiB."))
                        } else if let response = session.handle(line) {
                            try send(response)
                        }
                    }
                    if session.closed { return }
                    line.removeAll(keepingCapacity: true)
                    oversized = false
                } else if line.count == maxBytes {
                    oversized = true // Drain the rest of this frame without allocating.
                } else {
                    line.append(byte)
                }
            }
        }
    }

    private static func enabled(_ file: ConfigFile) -> ConfigDocument? {
        guard let document = try? file.read(), document.values["interfaces.mcp"] == "true" else { return nil }
        return document
    }

    private static func send(_ message: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes)
        if data.count > maxBytes {
            data = try JSONSerialization.data(withJSONObject: error(message["id"] ?? NSNull(), -32603, "Response too large."))
        }
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func error(_ id: Any, _ code: Int, _ message: String) -> Object {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    /// NSNumber also bridges JSON booleans to Int. Do not accept true as 1.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: number.objCType)) else { return nil }
        return number as? Int
    }

    private struct Session {
        let file: ConfigFile
        var version: String?
        var ready = false
        var closed = false
        // A reused ID must never repeat a side effect. Bound memory for long-lived clients.
        var received = Set<AnyHashable>()

        mutating func handle(_ data: Data) -> Object? {
            guard String(decoding: data, as: UTF8.self).utf8.elementsEqual(data), !data.contains(0),
                  let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
                return error(NSNull(), -32700, "Parse error")
            }
            guard let request = json as? Object, request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String, request["error"] == nil, request["result"] == nil else {
                return error(NSNull(), -32600, "Invalid request")
            }
            let params = request["params"] ?? Object()
            guard let rawID = request["id"] else {
                if method == "notifications/initialized", version != nil, params is Object { ready = true }
                return nil // Notifications cannot execute commands.
            }
            let id: AnyHashable
            if let number = integer(rawID) { id = number }
            else if let string = rawID as? String, string.utf8.count <= 1024 { id = string }
            else { return error(NSNull(), -32600, "Invalid request ID") }
            guard received.count < 65536 else {
                closed = true
                return error(id, -32600, "Session limit reached. Reconnect.")
            }
            guard received.insert(id).inserted else { return error(id, -32600, "Duplicate request ID") }
            guard let parameters = params as? Object else { return error(id, -32602, "Invalid parameters") }
            func success(_ result: Object) -> Object { ["jsonrpc": "2.0", "id": id, "result": result] }
            if method == "ping" { return success([:]) }
            if method == "initialize" {
                guard version == nil else { return error(id, -32600, "Already initialized") }
                guard let requested = parameters["protocolVersion"] as? String,
                      parameters["capabilities"] is Object, let info = parameters["clientInfo"] as? Object,
                      info["name"] is String, info["version"] is String else {
                    return error(id, -32602, "Invalid initialization parameters")
                }
                let accepted = versions.contains(requested) ? requested : versions[0]
                version = accepted
                return success(["protocolVersion": accepted, "capabilities": ["tools": ["listChanged": false]],
                                "serverInfo": ["name": "caffeinate", "version": "1.0.0"]])
            }
            guard ready else { return error(id, -32002, "Server not initialized") }
            guard method == "tools/list" || method == "tools/call" else { return error(id, -32601, "Method not found") }
            guard let document = enabled(file) else {
                closed = true
                return error(id, -32000, "MCP disabled or configuration invalid")
            }
            if method == "tools/list" { return success(["tools": Tool.allCases.map(\.descriptor)]) }
            guard let name = parameters["name"] as? String, let tool = Tool(rawValue: name),
                  let arguments = (parameters["arguments"] ?? Object()) as? Object else {
                return error(id, -32602, "Unknown tool or invalid call parameters")
            }
            let output = tool.execute(arguments, file: file, revision: document.revision)
            guard let encoded = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                return error(id, -32603, "Cannot encode tool result")
            }
            var result: Object = [
                "content": [["type": "text", "text": String(decoding: encoded, as: UTF8.self)]],
                "isError": output["ok"] as? Bool != true
            ]
            if let version, version >= "2025-06-18" { result["structuredContent"] = output }
            return success(result)
        }
    }

    private enum Tool: String, CaseIterable {
        case status = "caffeinate_status"
        case explain = "caffeinate_explain"
        case awake = "caffeinate_awake"
        case cancel = "caffeinate_cancel_timer"
        case lock = "caffeinate_lock"
        case get = "caffeinate_config_get"
        case validate = "caffeinate_config_validate"
        case preview = "caffeinate_config_preview"
        case apply = "caffeinate_config_apply"

        static let fields = ["power.keepAwake", "power.keepDisplayAwake", "clamshell.enabled", "clamshell.strategy"]
        static let strategies = ["virtualDisplayOnLock", "virtualDisplayAlways"]

        var summary: String {
            switch self {
            case .status: String(localized: "Read live Mac power, display, timer and lock status.")
            case .explain: String(localized: "Explain active settings and overrides on this Mac.")
            case .awake: String(localized: "Start a temporary keep-awake timer for a positive number of minutes.")
            case .cancel: String(localized: "Cancel the current timer and restore the effective defaults.")
            case .lock: String(localized: "Request a screen lock once. Check status for confirmation. Never retry an uncertain result.")
            case .get: String(localized: "Read supported power and virtual-display preferences and their revision.")
            case .validate: String(localized: "Validate the selected configuration and return its revision.")
            case .preview: String(localized: "Preview a single persistent preference change and obtain the current revision.")
            case .apply: String(localized: "Save one preference with the current revision returned by preview. Check live status separately.")
            }
        }

        var properties: Object {
            switch self {
            case .awake: return ["minutes": ["type": "integer", "minimum": 1]]
            case .preview, .apply:
                var fields: Object = [
                    "key": ["type": "string", "enum": Self.fields],
                    "value": ["description": String(localized: "Use a boolean except for clamshell.strategy, which takes a strategy name."),
                              "oneOf": [["type": "boolean"], ["type": "string", "enum": Self.strategies]]]
                ]
                if self == .apply { fields["revision"] = ["type": "string", "pattern": "^[a-f0-9]{64}$"] }
                return fields
            default: return [:]
            }
        }

        var descriptor: Object {
            let properties = properties
            let readOnly = ![Self.awake, .cancel, .lock, .apply].contains(self)
            let schema: Object = ["type": "object", "properties": properties, "required": properties.keys.sorted(),
                                  "additionalProperties": false]
            return ["name": rawValue, "description": summary, "inputSchema": schema,
                    "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly, "openWorldHint": false]]
        }

        func execute(_ arguments: Object, file: ConfigFile, revision: String) -> Object {
            guard Set(arguments.keys) == Set(properties.keys), let command = command(arguments, revision: revision) else {
                return ["ok": false, "error": String(localized: "Invalid arguments or stale revision. Check the tool schema and preview again.")]
            }
            do {
                var reply = try Caff.run(command, file: file, fromMCP: true)
                reply.removeValue(forKey: "file")
                reply.removeValue(forKey: "rules")
                reply.removeValue(forKey: "workDisplays")
                if let values = reply["values"] as? Object {
                    reply["values"] = values.filter { Self.fields.contains($0.key) }
                }
                if let plan = reply["plannedSettings"] as? Object {
                    let allowed = ["mode", "displayRequested", "shieldRequested", "strategy"]
                    reply["plannedSettings"] = plan.filter { allowed.contains($0.key) }
                }
                return reply
            } catch let failure as ConfigFileError {
                return ["ok": false, "error": failure.localizedDescription]
            } catch {
                return ["ok": false, "error": String(localized: "Operation failed. Verify the configuration and Mac app status before proceeding.")]
            }
        }

        private func command(_ input: Object, revision: String) -> [String]? {
            switch self {
            case .status: return ["status"]
            case .explain: return ["explain"]
            case .cancel: return ["awake", "--cancel"]
            case .lock: return ["lock"]
            case .get: return ["config", "get"]
            case .validate: return ["config", "validate"]
            case .awake:
                guard let minutes = integer(input["minutes"]), ControlRequest.validMinutes(minutes) else { return nil }
                return ["awake", "--duration", "\(minutes)m"]
            case .preview, .apply:
                guard let key = input["key"] as? String, Self.fields.contains(key) else { return nil }
                let value: String
                if key == "clamshell.strategy" {
                    guard let strategy = input["value"] as? String, Self.strategies.contains(strategy) else { return nil }
                    value = strategy
                } else {
                    guard let number = input["value"] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                    value = String(number.boolValue)
                }
                if self == .apply, input["revision"] as? String != revision { return nil }
                return ["config", "set", key, value, "--revision", revision] + (self == .preview ? ["--dry-run"] : [])
            }
        }
    }
}
