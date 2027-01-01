import Foundation

struct ConfigIssue: Error, LocalizedError, Sendable {
    let path: String
    let line: Int
    let column: Int
    let reason: String

    var errorDescription: String? { "\(path) (\(line), \(column)) — \(reason)" }
}

/// Validates the closed v1 grammar as it reads. Each leaf retains its original
/// UTF-8 span so edits do not reformat comments, escapes or line endings.
struct ConfigDocument: Sendable {
    let data: Data
    let values: [String: String]
    let rules: [AutomationRule]
    let workDisplays: [WorkDisplayProfile]
    private let leaves: [String: Leaf]
    private let syntax: RuleSyntax

    init(data: Data) throws {
        // Foundation's failable UTF-8 initializer strips the BOM, shifting
        // every edit. Require a lossless decode including any original BOM.
        let text = String(decoding: data, as: UTF8.self)
        guard text.utf8.elementsEqual(data) else {
            throw ConfigIssue(path: "$", line: 1, column: 1, reason: String(localized: "Save the file as UTF-8."))
        }
        var parser = Parser(text)
        try parser.parse()
        do {
            try AutomationRule.validate(parser.rules)
            try WorkDisplayProfile.validate(parser.workDisplays)
        } catch let issue as ConfigIssue {
            guard let location = parser.leaves[issue.path] else { throw issue }
            throw ConfigIssue(path: issue.path, line: location.line, column: location.column, reason: issue.reason)
        }
        self.data = data
        rules = parser.rules
        workDisplays = parser.workDisplays
        syntax = parser.syntax
        leaves = parser.leaves
        // Scalar settings can be read and edited by path. Rules are edited
        // as a collection to keep identifiers, priorities and order coherent.
        var settings = leaves.filter { !$0.key.contains("[") }.mapValues(\.value)
        // Absent in v1 files created before optional monitoring.
        if settings["monitoring.performance"] == nil {
            settings["monitoring.performance"] = "false"
            settings["monitoring.tasks"] = "false"
        }
        values = settings
    }

    func updating(_ changes: [String: String]) throws -> ConfigDocument {
        var edits: [(Range<Int>, String)] = []
        if leaves["monitoring.performance"] == nil,
           changes["monitoring.performance"] != nil || changes["monitoring.tasks"] != nil {
            let performance = changes["monitoring.performance"] ?? "false"
            let tasks = changes["monitoring.tasks"] ?? "false"
            guard Rule.boolean.accepts(performance), Rule.boolean.accepts(tasks) else {
                throw ConfigIssue(path: "monitoring", line: 1, column: 1, reason: Rule.boolean.hint)
            }
            if performance == "true" || tasks == "true" {
                let newline = data.range(of: Data("\r\n".utf8)) == nil ? "\n" : "\r\n"
                let group = ",\(newline)  \"monitoring\": { \"performance\": \(performance), \"tasks\": \(tasks) }"
                edits.append((syntax.rootEnd..<syntax.rootEnd, group))
            }
        }
        for (key, value) in changes.sorted(by: { $0.key < $1.key }) {
            if leaves[key] == nil && (key == "monitoring.performance" || key == "monitoring.tasks") { continue }
            guard values[key] != nil, let leaf = leaves[key] else {
                throw ConfigIssue(path: "$", line: 1, column: 1, reason: String(localized: "Choose an existing configuration field."))
            }
            guard leaf.value != value else { continue }
            guard leaf.rule.accepts(value) else {
                throw ConfigIssue(path: key, line: leaf.line, column: leaf.column, reason: leaf.rule.hint)
            }
            // String choices are all fixed ASCII identifiers in the local schema.
            edits.append((leaf.range, leaf.rule.quoted ? "\"\(value)\"" : value))
        }
        return try applying(edits)
    }

    /// Keep trivia outside rule objects (including comments between rules).
    /// Within an existing object, a value-only change edits just those tokens.
    func replacingRules(_ next: [AutomationRule]) throws -> ConfigDocument {
        guard rules != next else { return self }
        try AutomationRule.validate(next)
        return try replacingItems("rules", rules, with: next)
    }

    func replacingWorkDisplays(_ next: [WorkDisplayProfile]) throws -> ConfigDocument {
        guard workDisplays != next else { return self }
        try WorkDisplayProfile.validate(next)
        return try replacingItems("workDisplays", workDisplays, with: next)
    }

    private func replacingItems<Item: Encodable & Identifiable & Equatable>(
        _ key: String, _ items: [Item], with next: [Item]
    ) throws -> ConfigDocument {
        let rootEnd = syntax.rootEnd
        let syntax = syntax.arrays[key] ?? ArraySyntax()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let newline = data.range(of: Data("\r\n".utf8)) == nil ? "\n" : "\r\n"
        let separator = "," + newline + "    "
        var edits: [(Range<Int>, String)] = []

        func literal(_ rule: Item) throws -> String {
            if let old = items.firstIndex(of: rule) {
                let range = syntax.objects[old]
                let start = data.startIndex
                return String(decoding: data[(start + range.lowerBound)..<(start + range.upperBound)], as: UTF8.self)
            }
            return String(decoding: try encoder.encode(rule), as: UTF8.self)
        }

        guard let arrayStart = syntax.arrayStart else {
            let list = try next.map(literal).joined(separator: separator)
            let field = ",\(newline)  \"\(key)\": [\(newline)    \(list)\(newline)  ]"
            return try applying([(rootEnd..<rootEnd, field)])
        }

        // For deletion, keep surviving objects in their original slots.
        let surviving = items.indices.filter { i in next.contains { $0.id == items[i].id } }
        let slots = surviving.count == next.count ? surviving : Array(items.indices.prefix(next.count))
        for index in items.indices {
            let range = syntax.objects[index]
            guard let target = slots.firstIndex(of: index) else {
                edits.append((range, ""))
                if let comma = syntax.commas[index] { edits.append((comma..<(comma + 1), "")) }
                continue
            }
            if target == next.count - 1, let comma = syntax.commas[index] {
                edits.append((comma..<(comma + 1), ""))
            }
            guard items[index] != next[target] else { continue }
            let replacement = try literal(next[target])
            if items[index].id != next[target].id {
                edits.append((range, replacement))
            } else {
                edits += try editingItem(at: index, key: key, replacement: replacement)
            }
        }
        if next.count > items.count {
            let offset = syntax.objects.last?.upperBound ?? arrayStart
            let added = try next.dropFirst(items.count).map(literal).joined(separator: separator)
            edits.append((offset..<offset, (items.isEmpty ? "" : separator) + added))
        }
        return try applying(edits)
    }

    private func editingItem(at index: Int, key: String, replacement: String) throws -> [(Range<Int>, String)] {
        let prefix = "\(key)[\(index)]"
        var parsed = Parser(replacement)
        try parsed.read(key == "rules" ? .automation : .workDisplay, path: prefix)
        var edits: [(Range<Int>, String)] = []
        for (path, value) in parsed.leaves {
            if let old = leaves[path], old.value != value.value {
                if case .uuid = old.rule, UUID(uuidString: old.value) == UUID(uuidString: value.value) { continue }
                let literal = String(decoding: replacement.utf8.dropFirst(value.range.lowerBound).prefix(value.range.count), as: UTF8.self)
                edits.append((old.range, literal))
            }
        }

        guard key == "rules" else { return edits }
        // Only the two optional field sets can change shape. Keep separators
        // between retained members and preserve comments around the removed ones.
        for group in ["when", "set"] {
            let parent = prefix + "." + group
            let members = syntax.members[parent] ?? []
            let lastKept = members.last { parsed.leaves[$0.path] != nil }
            let additions = parsed.leaves.keys.sorted().compactMap { path -> String? in
                guard path.hasPrefix(parent + "."), leaves[path] == nil,
                      let value = parsed.leaves[path] else { return nil }
                return "\"\(path.dropFirst(parent.count + 1))\": \(value.literal)"
            }
            for member in members {
                if parsed.leaves[member.path] == nil {
                    edits.append((member.range, ""))
                }
                if let comma = member.comma, parsed.leaves[member.path] == nil || member.path == lastKept?.path {
                    edits.append((comma..<(comma + 1), ""))
                }
            }
            if !additions.isEmpty, let offset = lastKept?.range.upperBound ?? members.last?.range.upperBound {
                let separator = lastKept == nil ? "" : ", "
                edits.append((offset..<offset, separator + additions.joined(separator: ", ")))
            }
        }
        return edits
    }

    private struct Member: Sendable {
        let path: String
        let range: Range<Int>
        let comma: Int?
    }

    private struct RuleSyntax: Sendable {
        var rootEnd = 0
        var arrays: [String: ArraySyntax] = [:]
        var members: [String: [Member]] = [:]
    }

    private struct ArraySyntax: Sendable {
        var arrayStart: Int?
        var objects: [Range<Int>] = []
        var commas: [Int: Int] = [:]
    }

    private func applying(_ edits: [(Range<Int>, String)]) throws -> ConfigDocument {
        if edits.isEmpty { return self }
        var result = data
        // At the same offset remove an obsolete comma before inserting text.
        let descending = edits.sorted {
            ($0.0.lowerBound, $0.0.upperBound) > ($1.0.lowerBound, $1.0.upperBound)
        }
        for (range, literal) in descending {
            let start = result.startIndex
            result.replaceSubrange((start + range.lowerBound)..<(start + range.upperBound), with: literal.utf8)
        }
        return try ConfigDocument(data: result)
    }

    private struct Leaf: Sendable {
        let value: String
        let rule: Rule
        let range: Range<Int>
        let line: Int
        let column: Int

        var literal: String { rule.quoted ? "\"\(value)\"" : value }
    }

    private enum Rule: Sendable {
        case object([String: Rule], partial: Bool = false)
        case rules, workDisplays, unsigned, uuid, displayName
        case identifier
        case priority
        case boolean
        case version
        case choice([String])

        static let root: Rule = .object([
            "$schema": .choice(["./config.schema.json"]),
            "version": .version,
            "power": .object([
                "keepAwake": .boolean, "keepDisplayAwake": .boolean, "autoRevertOnBattery": .boolean
            ]),
            "clamshell": .object([
                "enabled": .boolean,
                "strategy": .choice(["virtualDisplayOnLock", "virtualDisplayAlways"]),
                "displayPreset": .choice(["keep-alive"])
            ]),
            "network": .object([
                "lan": .object(["enabled": .boolean]),
                "relay": .object(["enabled": .boolean])
            ]),
            "interfaces": .object(["cli": .boolean, "mcp": .boolean]),
            "monitoring": .object(["performance": .boolean, "tasks": .boolean]),
            "rules": .rules, "workDisplays": .workDisplays
        ])

        static let automation: Rule = .object([
            "id": .identifier, "enabled": .boolean, "priority": .priority,
            "when": .object([
                "power": .choice(["ac", "battery"]), "locked": .boolean, "lidClosed": .boolean,
                "externalDisplays": .choice(["none", "connected"])
            ], partial: true),
            "set": .object([
                "mode": .choice(["off", "standard", "clamshellShield"]), "keepDisplayAwake": .boolean,
                "strategy": .choice(["virtualDisplayOnLock", "virtualDisplayAlways"])
            ], partial: true)
        ])

        static let workDisplay: Rule = .object([
            "id": .uuid, "serial": .unsigned, "name": .displayName,
            "width": .unsigned, "height": .unsigned, "refreshRate": .unsigned,
            "hiDPI": .boolean, "rotation": .unsigned,
            "placement": .choice(WorkDisplayProfile.Placement.allCases.map(\.rawValue))
        ])

        var quoted: Bool {
            switch self {
            case .choice, .identifier, .uuid, .displayName: true
            default: false
            }
        }

        func accepts(_ value: String) -> Bool {
            switch self {
            case .boolean: value == "true" || value == "false"
            case .version: value == "1"
            case .choice(let options): options.contains(value)
            case .identifier, .displayName: true // Collection validation checks format and uniqueness.
            case .priority:
                Int(value).map { (0...1000).contains($0) && String($0) == value } == true
            case .unsigned: UInt32(value).map { String($0) == value } == true
            case .uuid: UUID(uuidString: value) != nil
            case .object, .rules, .workDisplays: false
            }
        }

        var hint: String {
            switch self {
            case .boolean: String(localized: "Use true or false without quotes.")
            case .version: String(localized: "Only configuration version 1 is supported.")
            case .choice(let options): String(localized: "Use one of these values in double quotes: \(options.joined(separator: ", ")).")
            case .identifier: String(localized: "Use 1–48 letters (A–Z), digits, underscores or hyphens.")
            case .priority: String(localized: "Use an integer from 0 to 1000.")
            case .displayName: String(localized: "Enter a short display name without line breaks or surrounding spaces.")
            case .unsigned: String(localized: "Use a nonnegative integer.")
            case .uuid: String(localized: "Each work display needs a unique UUID.")
            case .workDisplays: String(localized: "Save up to 16 work displays.")
            case .rules: String(localized: "Use an array of up to 32 automation rules.")
            case .object: String(localized: "Expected an object.")
            }
        }
    }

    private struct Parser {
        let text: String
        var index: String.Index
        var line = 1
        var column = 1
        var leaves: [String: Leaf] = [:]
        var rules: [AutomationRule] = []
        var workDisplays: [WorkDisplayProfile] = []
        var syntax = RuleSyntax()

        init(_ text: String) {
            self.text = text
            index = text.startIndex
            if current == "\u{FEFF}" { text.unicodeScalars.formIndex(after: &index) }
        }

        var current: Unicode.Scalar? {
            index == text.endIndex ? nil : text.unicodeScalars[index]
        }

        var offset: Int { text.utf8.distance(from: text.startIndex, to: index) }

        mutating func advance() {
            guard let char = current else { return }
            text.unicodeScalars.formIndex(after: &index)
            if char == "\r" || char == "\n" {
                if char == "\r", current == "\n" { text.unicodeScalars.formIndex(after: &index) }
                line += 1
                column = 1
            } else {
                column += 1
            }
        }

        mutating func consume(_ char: Unicode.Scalar) -> Bool {
            guard current == char else { return false }
            advance()
            return true
        }

        func issue(_ path: String, _ reason: String) -> ConfigIssue {
            ConfigIssue(path: path, line: line, column: column, reason: reason)
        }

        mutating func skipTrivia(_ path: String) throws {
            while let char = current {
                switch char {
                case " ", "\t", "\r", "\n": advance()
                case "/":
                    let start = issue(path, String(localized: "Expected a line comment or a closed block comment."))
                    advance()
                    if consume("/") {
                        while current != nil && current != "\r" && current != "\n" { advance() }
                    } else if consume("*") {
                        while true {
                            guard current != nil else { throw start }
                            if consume("*") {
                                if consume("/") { break }
                            } else { advance() }
                        }
                    } else { throw start }
                default: return
                }
            }
        }

        mutating func string(_ path: String) throws -> String {
            let start = index
            let invalid = issue(path, String(localized: "Use a complete double-quoted JSON string with valid escapes."))
            guard consume("\"") else { throw invalid }
            while current != nil {
                if consume("\"") {
                    let bytes = Data(text.utf8[start..<index])
                    guard let value = try? JSONDecoder().decode(String.self, from: bytes) else { throw invalid }
                    return value
                }
                if consume("\\") && current == nil { throw invalid }
                advance()
            }
            throw invalid
        }

        mutating func parse() throws {
            try skipTrivia("$")
            try read(.root, path: "$")
            try skipTrivia("$")
            guard current == nil else { throw issue("$", String(localized: "Remove trailing content after the root object.")) }
        }

        mutating func read(_ rule: Rule, path: String) throws {
            switch rule {
            case .object(let fields, let partial): return try object(fields, path: path, partial: partial)
            case .rules, .workDisplays: return try itemArray(path, hint: rule.hint)
            default: break
            }
            let start = offset
            let location = issue(path, rule.hint)
            let value: String
            if rule.quoted {
                guard current == "\"" else { throw location }
                value = try string(path)
            } else {
                let first = index
                while let char = current, ![" ", "\t", "\r", "\n", ",", "}", "/"].contains(char) { advance() }
                value = String(text.unicodeScalars[first..<index])
            }
            guard rule.accepts(value) else { throw location }
            leaves[path] = Leaf(value: value, rule: rule, range: start..<offset,
                                line: location.line, column: location.column)
        }

        mutating func itemArray(_ key: String, hint: String) throws {
            guard consume("[") else { throw issue(key, hint) }
            let isRules = key == "rules"
            var array = ArraySyntax(arrayStart: offset)
            try skipTrivia(key)
            while current != "]" {
                let index = array.objects.count
                let path = "\(key)[\(index)]"
                guard index < (isRules ? 32 : WorkDisplayProfile.capacity) else { throw issue(path, hint) }
                let start = offset
                try read(isRules ? .automation : .workDisplay, path: path)
                array.objects.append(start..<offset)
                func value(_ key: String) -> String? { leaves[path + "." + key]?.value }
                if isRules, let id = value("id"), let priority = value("priority").flatMap(Int.init) {
                    rules.append(AutomationRule(
                        id: id, enabled: value("enabled") == "true", priority: priority,
                        when: .init(power: value("when.power"), locked: value("when.locked").flatMap(Bool.init),
                                    lidClosed: value("when.lidClosed").flatMap(Bool.init),
                                    externalDisplays: value("when.externalDisplays")),
                        set: .init(mode: value("set.mode"), keepDisplayAwake: value("set.keepDisplayAwake").flatMap(Bool.init),
                                   strategy: value("set.strategy"))
                    ))
                } else if !isRules, let id = value("id").flatMap(UUID.init(uuidString:)),
                          let serial = value("serial").flatMap(UInt32.init), let name = value("name"),
                          let width = value("width").flatMap(Int.init), let height = value("height").flatMap(Int.init),
                          let rate = value("refreshRate").flatMap(Int.init), let rotation = value("rotation").flatMap(Int.init),
                          let placement = value("placement").flatMap(WorkDisplayProfile.Placement.init(rawValue:)) {
                    workDisplays.append(.init(id: id, serial: serial, name: name, width: width, height: height,
                                              refreshRate: rate, hiDPI: value("hiDPI") == "true",
                                              rotation: rotation, placement: placement))
                } else {
                    throw issue(path, String(localized: "Add the required field."))
                }
                try skipTrivia(path)
                if current == "]" { break }
                array.commas[index] = offset
                guard consume(",") else { throw issue(path, String(localized: "Expected a comma or a closing bracket.")) }
                try skipTrivia(key)
                guard current != "]" else { throw issue(key, String(localized: "Remove the trailing comma.")) }
            }
            advance()
            syntax.arrays[key] = array
        }

        mutating func object(_ fields: [String: Rule], path: String, partial: Bool) throws {
            guard consume("{") else { throw issue(path, String(localized: "Expected an object.")) }
            try skipTrivia(path)
            var seen = Set<String>()
            while current != "}" {
                let keyLine = line, keyColumn = column, keyStart = offset
                let key = try string(path)
                // Avoid echoing unrecognized user text, including pasted credentials.
                guard let rule = fields[key] else {
                    throw ConfigIssue(path: path, line: keyLine, column: keyColumn,
                                      reason: String(localized: "Remove the unknown field or check its spelling."))
                }
                let child = path == "$" ? key : path + "." + key
                guard seen.insert(key).inserted else {
                    throw ConfigIssue(path: child, line: keyLine, column: keyColumn,
                                      reason: String(localized: "Remove the duplicate field."))
                }
                try skipTrivia(child)
                guard consume(":") else { throw issue(child, String(localized: "Expected a colon after the key.")) }
                try skipTrivia(child)
                try read(rule, path: child)
                let valueEnd = offset
                if path == "$" { syntax.rootEnd = valueEnd }
                try skipTrivia(child)
                if partial {
                    let member = Member(path: child, range: keyStart..<valueEnd, comma: current == "," ? offset : nil)
                    syntax.members[path, default: []].append(member)
                }
                if current == "}" { break }
                guard consume(",") else { throw issue(child, String(localized: "Expected a comma or a closing brace.")) }
                try skipTrivia(path)
                guard current != "}" else { throw issue(path, String(localized: "Remove the trailing comma.")) }
            }
            if partial && seen.isEmpty {
                throw issue(path, String(localized: "Choose at least one condition and one action."))
            }
            if !partial, let missing = fields.keys.sorted().first(where: {
                !(path == "$" && ($0 == "$schema" || $0 == "rules" || $0 == "workDisplays" || $0 == "monitoring")) && !seen.contains($0)
            }) {
                throw issue(path == "$" ? missing : path + "." + missing, String(localized: "Add the required field."))
            }
            advance()
        }
    }
}
