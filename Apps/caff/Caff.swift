import Foundation
import Darwin

/// File operations are available even when the app is closed. Only runtime
/// commands use IPC, and none of them launch the app or retry an operation.
@main
enum Caff {
    static let usage = """
    caff [--config PATH] [--json] COMMAND

    mcp                                     \(String(localized: "Serve MCP tools over standard input and output"))
    config init | path | validate [PATH] | get [KEY] | reload
    config diff [CANDIDATE]                 \(String(localized: "Compare against the current or last accepted file"))
    config set KEY VALUE [--dry-run]        \(String(localized: "Preserve comments and formatting"))
    config rollback [--dry-run]             \(String(localized: "Restore a previous validated revision"))
    status | explain                        \(String(localized: "Query the running Mac app"))
    monitor                                 \(String(localized: "Read the local monitoring summary"))
    tasks list | tasks remove SOURCE ID
    tasks report SOURCE ID STATE [--progress 0..100] [--title TEXT] [--ttl SECONDS]
    \(String(localized: "Task states")): running, waiting, succeeded, failed, cancelled
    displays list                           \(String(localized: "List saved and connected work displays"))
    displays mount|unmount UUID --revision UUID
    awake --duration 30m|2h | awake --cancel
    lock                                    \(String(localized: "Request a lock once, then check status"))

    \(String(localized: "For guarded writes, pass --revision HASH from a previous validation or preview."))
    \(String(localized: "Use --json for stable machine-readable results, including errors."))
    """

    struct UsageError: LocalizedError {
        var errorDescription: String? { String(localized: "Invalid arguments. Run caff --help.") }
    }

    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] || args == ["-h"] {
            print(usage)
            return
        }
        let json = removeFlag("--json", from: &args)
        var serving = false
        var file = ConfigFile.standard
        do {
            if let path = try option("--config", from: &args) {
                file = ConfigFile(url: URL(fileURLWithPath: path).standardizedFileURL)
            }
            if args == ["mcp"] {
                serving = true
                try MCPServer.run(file: file)
                return
            }
            if args.count == 3, args.prefix(2) == ["config", "validate"] {
                let path = args.removeLast()
                guard !path.hasPrefix("--"), !path.isEmpty else { throw UsageError() }
                file = ConfigFile(url: URL(fileURLWithPath: path).standardizedFileURL)
            }
            let result = try run(args, file: file)
            try output(result, json: json)
            if result["ok"] as? Bool == false { exit(1) }
        } catch {
            var failure: [String: Any] = ["ok": false, "file": file.url.path, "error": error.localizedDescription]
            if let issue = error as? ConfigIssue {
                failure["field"] = issue.path
                failure["line"] = issue.line
                failure["column"] = issue.column
                failure["reason"] = issue.reason
            }
            if json && !serving {
                try? output(failure, json: true)
            } else {
                FileHandle.standardError.write(Data("caff: \(error.localizedDescription)\n".utf8))
            }
            exit(error is UsageError || error is AgentTaskError ? 2 : 1)
        }
    }

    static func removeFlag(_ name: String, from args: inout [String]) -> Bool {
        guard let index = args.firstIndex(of: name) else { return false }
        args.remove(at: index)
        return true
    }

    static func option(_ name: String, from args: inout [String]) throws -> String? {
        guard let index = args.firstIndex(of: name) else { return nil }
        guard args.indices.contains(index + 1), !args[index + 1].isEmpty,
              !args[index + 1].hasPrefix("--") else { throw UsageError() }
        let value = args[index + 1]
        args.removeSubrange(index...index + 1)
        return value
    }

    static func output(_ result: [String: Any], json: Bool) throws {
        let options: JSONSerialization.WritingOptions = json ? [.sortedKeys, .withoutEscapingSlashes]
                                                             : [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let data = try JSONSerialization.data(withJSONObject: result, options: options)
        print(String(decoding: data, as: UTF8.self))
    }

    static func run(_ args: [String], file: ConfigFile, fromMCP: Bool = false) throws -> [String: Any] {
        if args.first == "config", args != ["config", "reload"] {
            return try configure(Array(args.dropFirst()), file: file)
        }
        var request: ControlRequest
        switch args {
        case ["displays", "list"]: request = .init(action: .displays)
        case ["monitor"]: request = .init(action: .monitor)
        case ["tasks", "list"]: request = .init(action: .taskList)
        case ["status"]: request = .init(action: .status)
        case ["explain"]: request = .init(action: .explain)
        case ["config", "reload"]: request = .init(action: .reload)
        case ["lock"]: request = .init(action: .lock)
        case ["awake", "--cancel"]: request = .init(action: .cancel)
        default:
            if args.prefix(2) == ["tasks", "report"] {
                request = .init(action: .taskReport, report: try AgentTaskReport.parse(Array(args.dropFirst(2))))
                break
            }
            if args.count == 4, args.prefix(2) == ["tasks", "remove"] {
                try AgentTaskReport.validateIdentity(source: args[2], id: args[3])
                request = .init(action: .taskRemove, taskSource: args[2], taskID: args[3])
                break
            }
            if args.count == 5, args[0] == "displays", ["mount", "unmount"].contains(args[1]),
               let id = UUID(uuidString: args[2]), args[3] == "--revision", let revision = UUID(uuidString: args[4]) {
                request = .init(action: args[1] == "mount" ? .mountDisplay : .unmountDisplay,
                                profileID: id, displayRevision: revision)
                break
            }
            guard args.count == 3, args.prefix(2) == ["awake", "--duration"],
                  let unit = args[2].last, unit == "m" || unit == "h",
                  let value = Int(args[2].dropLast()), value > 0, value <= Int.max / 60 else { throw UsageError() }
            let minutes = value * (unit == "h" ? 60 : 1)
            guard ControlRequest.validMinutes(minutes) else { throw UsageError() }
            request = .init(action: .awake, minutes: minutes)
        }
        request.fromMCP = fromMCP
        let data = try LocalControlClient.request(JSONEncoder().encode(request), configURL: file.url)
        let reply = try JSONDecoder().decode(ControlReply.self, from: data)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONSerialization.jsonObject(with: encoder.encode(reply)) as? [String: Any] ?? ["ok": false]
    }

    static func configure(_ arguments: [String], file: ConfigFile) throws -> [String: Any] {
        var args = arguments
        let dryRun = removeFlag("--dry-run", from: &args)
        let expected = try option("--revision", from: &args)
        guard let command = args.first else { throw UsageError() }
        if command != "set" && command != "rollback", dryRun || expected != nil { throw UsageError() }
        var result: [String: Any] = ["ok": true, "file": file.url.path]
        switch command {
        case "path" where args.count == 1: return result
        case "init" where args.count == 1:
            let seed: ConfigDocument
            if let saved = try? file.readLastGood() {
                seed = saved
            } else if file.url.standardizedFileURL == ConfigFile.standard.url.standardizedFileURL,
                      let defaults = UserDefaults(suiteName: "com.caffeinate.mac") {
                seed = try PowerPreferences.migrate(defaults)
            } else {
                seed = try PowerPreferences.initial()
            }
            let document = try file.createIfNeeded(seed)
            try file.installSchemaIfMissing()
            result["revision"] = document.revision
        case "validate" where args.count == 1:
            result["revision"] = try file.read().revision
        case "get" where args.count <= 2:
            let current = try file.read()
            result["revision"] = current.revision
            if args.count == 1 || args[1] == "rules" {
                result["rules"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current.rules))
            }
            if args.count == 1 || args[1] == "workDisplays" {
                result["workDisplays"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current.workDisplays))
            }
            if args.count == 2, ["rules", "workDisplays"].contains(args[1]) { return result }
            if args.count == 2 {
                guard let value = current.values[args[1]] else { throw UsageError() }
                result["value"] = literal(value)
            } else {
                result["values"] = current.values.mapValues(literal)
            }
        case "diff" where args.count <= 2:
            let current = try file.read()
            let before = args.count == 1 ? try file.readLastGood() : current
            let after = args.count == 1 ? current : try ConfigFile(url: URL(fileURLWithPath: args[1])).read()
            result["revision"] = before.revision
            result["candidateRevision"] = after.revision
            result["changes"] = changes(from: before, to: after)
            result["plannedSettings"] = plan(after)
        case "set" where args.count == 3, "rollback" where args.count == 1:
            let revision = try file.currentRevision()
            guard expected == nil || expected == revision else { throw ConfigFileError.conflict }
            let current = try? file.read()
            guard current == nil || current?.revision == revision else { throw ConfigFileError.conflict }
            let candidate: ConfigDocument
            if command == "set" {
                let update = [args[1]: args[2]]
                if dryRun {
                    let document = try current ?? file.read()
                    guard document.revision == revision else { throw ConfigFileError.conflict }
                    candidate = try document.updating(update)
                } else {
                    candidate = try file.update(update, expectedRevision: revision)
                }
            } else {
                candidate = try dryRun ? file.rollbackCandidate() : file.rollback(expectedRevision: revision)
            }
            if dryRun, try file.currentRevision() != revision { throw ConfigFileError.conflict }
            result["dryRun"] = dryRun
            result["revision"] = dryRun ? revision : candidate.revision
            result["previousRevision"] = revision
            result["candidateRevision"] = candidate.revision
            result["changes"] = changes(from: current, to: candidate)
            result["plannedSettings"] = plan(candidate)
        default: throw UsageError()
        }
        return result
    }

    private static func plan(_ document: ConfigDocument) -> [String: Any] {
        let preferences = PowerPreferences(document)
        return ["mode": preferences.mode.rawValue, "displayRequested": preferences.mode != .off && preferences.display,
                "shieldRequested": preferences.mode == .clamshellShield, "strategy": preferences.strategy.rawValue,
                "batteryProtection": preferences.battery, "lanEnabled": preferences.lan, "relayEnabled": preferences.relay,
                "cliEnabled": preferences.cli,
                "performanceEnabled": preferences.performance, "tasksEnabled": preferences.tasks,
                "mcpEnabled": preferences.mcp, "enabledRules": document.rules.filter(\.enabled).count]
    }

    private static func literal(_ value: String) -> Any {
        switch value {
        case "true": true
        case "false": false
        case "1": 1
        default: value
        }
    }

    private static func changes(from old: ConfigDocument?, to new: ConfigDocument) -> [[String: Any]] {
        var result: [[String: Any]] = Set(old?.values.keys.map { $0 } ?? []).union(new.values.keys).sorted().compactMap { key in
            let before = old?.values[key]
            let after = new.values[key]
            guard before != after else { return nil }
            return ["field": key, "before": before.map(literal) ?? NSNull(), "after": after.map(literal) ?? NSNull()]
        }
        func compare<T: Encodable & Equatable & Identifiable>(_ old: [T], _ new: [T], key: String) where T.ID: CustomStringConvertible {
            let before = Dictionary(uniqueKeysWithValues: old.map { ($0.id.description, $0) })
            let after = Dictionary(uniqueKeysWithValues: new.map { ($0.id.description, $0) })
            for id in Set(before.keys).union(after.keys).sorted() where before[id] != after[id] {
                func object(_ item: T?) -> Any {
                    guard let item, let data = try? JSONEncoder().encode(item),
                          let value = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
                    return value
                }
                result.append(["field": "\(key).\(id)", "before": object(before[id]), "after": object(after[id])])
            }
        }
        compare(old?.rules ?? [], new.rules, key: "rules")
        compare(old?.workDisplays ?? [], new.workDisplays, key: "workDisplays")
        return result
    }
}
