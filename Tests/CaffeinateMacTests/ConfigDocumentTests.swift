import Foundation
import Testing

struct ConfigDocumentTests {
    private let source = #"""
    {
      "version": 1,
      "power": {"keepAwake": true, "keepDisplayAwake": false, "autoRevertOnBattery": true},
      "clamshell": {"enabled": true, "displayPreset": "keep-alive", "strategy": "virtualDisplayOnLock"},
      "network": {"lan": {"enabled": true}, "relay": {"enabled": false}},
      "interfaces": {"cli": true, "mcp": false}
    }
    """#

    @Test func exampleMatchesLocalRules() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let input = try Data(contentsOf: root.appending(path: "docs/examples/config.jsonc"))
        let document = try ConfigDocument(data: input)
        #expect(document.values["$schema"] == "./config.schema.json")
        #expect(document.values["version"] == "1")
        #expect(document.values["network.relay.enabled"] == "false")
        #expect(document.values["clamshell.strategy"] == "virtualDisplayOnLock")
        #expect(try document.updating(document.values).data == input)
    }

    @Test func preservesCommentsEscapesAndLineEndings() throws {
        let prefix = "\u{FEFF}// 🧭 保留 \"keepDisplayAwake\": false\r\n"
        let original = source
            .replacingOccurrences(of: "keepAwake", with: #"keep\u0041wake"#)
            .replacingOccurrences(of: "virtualDisplayOnLock", with: #"virtualDisplayOn\u004cock"#)
            .replacingOccurrences(of: #""version": 1"#, with: #""version" /**/ : 1 /* ":" // */"#)
            .replacingOccurrences(of: "\n", with: "\r\n")
        let input = Data((prefix + original).utf8)
        let doc = try ConfigDocument(data: input)
        #expect(doc.values["power.keepAwake"] == "true")
        #expect(doc.values["clamshell.strategy"] == "virtualDisplayOnLock")
        #expect(try doc.updating(["clamshell.strategy": "virtualDisplayOnLock"]).data == input)
        let updated = try doc.updating(["power.keepDisplayAwake": "true", "clamshell.strategy": "virtualDisplayAlways"])
        let expected = original
            .replacingOccurrences(of: #""keepDisplayAwake": false"#, with: #""keepDisplayAwake": true"#)
            .replacingOccurrences(of: #"virtualDisplayOn\u004cock"#, with: "virtualDisplayAlways")
        #expect(updated.data == Data((prefix + expected).utf8))
        #expect(updated.values["clamshell.strategy"] == "virtualDisplayAlways")
        #expect(doc.data == input)
    }

    @Test func strictSyntaxAndClosedSchema() throws {
        let cases: [(String, String, String)] = [
            (#""version": 1"#, #""version": 2"#, "version"),
            (#""version": 1"#, #""version": 1, "\u0076ersion": 1"#, "version"),
            (#""version": 1"#, #""version": 1, "extra": true"#, "$"),
            (#""keepAwake": true"#, #""keepAwake": "true""#, "power.keepAwake"),
            (#""keepAwake": true"#, #""keepAwake": tr/**/ue"#, "power.keepAwake"),
            (#""keepAwake": true, "#, "", "power.keepAwake"),
            (#""keepAwake": true"#, #""keepAwake": true, "keepAwake": false"#, "power.keepAwake"),
            (#""mcp": false"#, #""mcp": "true""#, "interfaces.mcp"),
            (#""mcp": false"#, #""mcp": false, /* end */"#, "interfaces"),
            (#""relay": {"enabled": false}"#, #""relay": {"enabled": "true"}"#, "network.relay.enabled"),
            ("keep-alive", "keep-//alive", "clamshell.displayPreset"),
            ("virtualDisplayOnLock", "systemDisableSleep", "clamshell.strategy"),
            ("virtualDisplayOnLock", #"virtualDisplay\q"#, "clamshell.strategy"),
            (#""version": 1"#, #""$schema": "https://example.invalid/schema", "version": 1"#, "$schema")
        ]
        for (before, after, path) in cases {
            let bad = source.replacingOccurrences(of: before, with: after)
            let issue = try #require(throws: ConfigIssue.self) { try ConfigDocument(data: Data(bad.utf8)) }
            #expect(issue.path == path)
            #expect(issue.column > 0 && issue.line > 0)
        }
        for data in [Data([0xff]), Data((source + "/*").utf8), Data((source + "{}").utf8), Data()] {
            #expect(throws: ConfigIssue.self) { try ConfigDocument(data: data) }
        }
    }

    @Test func diagnosticsAreLocatedAndDoNotEchoInput() throws {
        let bad = "{\r\n  /*值*/ \"version\": \"PRIVATE-INPUT\"\r\n}"
        let issue = try #require(throws: ConfigIssue.self) { try ConfigDocument(data: Data(bad.utf8)) }
        #expect(issue.line == 2 && issue.column == 20)
        #expect(!issue.localizedDescription.contains("PRIVATE-INPUT"))
        let unknown = #"{ "PRIVATE-INPUT": false }"#
        let keyIssue = try #require(throws: ConfigIssue.self) { try ConfigDocument(data: Data(unknown.utf8)) }
        #expect(!keyIssue.localizedDescription.contains("PRIVATE-INPUT"))
        let doc = try ConfigDocument(data: Data(source.utf8))
        for change in [["network.relay.enabled": "1"], ["power.keepAwake": "1"], ["PRIVATE-INPUT": "true"],
                       ["clamshell.strategy": #"virtualDisplayAlways", "unexpected": "PRIVATE-INPUT"#]] {
            let updateIssue = try #require(throws: ConfigIssue.self) { try doc.updating(change) }
            #expect(!updateIssue.localizedDescription.contains("PRIVATE-INPUT"))
        }
    }
}

extension ConfigDocumentTests {
    private var first: String {
        #"{ "id":"desk", /* keep this */ "enabled":true, "priority":100, "when":{"power":"ac","locked":true}, "set":{"mode":"standard"} }"#
    }

    private func document(_ contents: String) throws -> ConfigDocument {
        let input = source.replacingOccurrences(of: #""version": 1"#, with: """
        "version": 1,
          "rules": \(contents)
        """)
        return try ConfigDocument(data: Data(input.utf8))
    }

    @Test func optionalRulesAndExplicitMCP() throws {
        let original = try ConfigDocument(data: Data(source.utf8))
        #expect(original.rules.isEmpty)
        #expect(try original.replacingRules([]).data == original.data)
        let rule = AutomationRule(
            id: "test_01", enabled: true, priority: 0,
            when: .init(power: "ac", locked: false, lidClosed: true, externalDisplays: "none"),
            set: .init(mode: "clamshellShield", keepDisplayAwake: false, strategy: "virtualDisplayAlways")
        )
        let inserted = try original.replacingRules([rule])
        #expect(inserted.rules == [rule])
        #expect(inserted.values == original.values)
        let edited = try inserted.updating(["interfaces.mcp": "true"])
        #expect(edited.values["interfaces.mcp"] == "true" && edited.rules == [rule])
        #expect(throws: ConfigIssue.self) { try edited.updating(["rules[0].enabled": "false"]) }
        #expect(try edited.replacingRules([]).rules == [])
        #expect(try document("[/* empty */]").replacingRules([rule]).rules == [rule])
    }

    @Test func preservesRuleTriviaAndUntouchedSiblings() throws {
        let second = first.replacingOccurrences(of: "desk", with: "other-id")
        let original = try document("[\n    \(first), // second rule\n    \(second)\n  ]")
        var changed = original.rules
        changed[0].priority = 999
        changed[0].when.locked = false
        let expected = first
            .replacingOccurrences(of: "100", with: "999")
            .replacingOccurrences(of: #""locked":true"#, with: #""locked":false"#)
        let updated = try original.replacingRules(changed)
        #expect(try updated.data == document("[\n    \(expected), // second rule\n    \(second)\n  ]").data)
        let removed = try updated.replacingRules([changed[1]])
        #expect(String(decoding: removed.data, as: UTF8.self).contains("// second rule\n    " + second))
        #expect(removed.rules == [changed[1]])
        let appended = try removed.replacingRules([changed[1], changed[0]])
        #expect(appended.rules == [changed[1], changed[0]])
        #expect(try appended.replacingRules([changed[1]]).rules == [changed[1]])
        #expect(try appended.replacingRules([]).rules.isEmpty)
    }

    @Test func nestedRulesAreClosedAndBounded() throws {
        let invalid: [(String, String)] = [
            ("desk", "spaces here"), ("desk", ""), ("desk", String(repeating: "a", count: 49)),
            ("100", "-1"), ("100", "1001"), ("100", "1.1"), ("100", "01"),
            (#""enabled":true"#, #""enabled":1"#),
            (#""power":"ac""#, #""power":"usb""#),
            (#""power":"ac""#, #""externalDisplays":"false""#),
            (#""power":"ac""#, #""locked":false"#),
            (#""power":"ac""#, #""extra":"ac""#),
            (#""power":"ac","locked":true"#, ""),
            (#""mode":"standard""#, ""),
            (#""mode":"standard""#, #""strategy":"hybrid""#),
            (#""mode":"standard""#, #""mode":"lock""#),
            (#""mode":"standard""#, #""lockScreen":true"#),
            (#""mode":"standard""#, #""mode":"standard","#),
            (#""priority":100, "#, "")
        ]
        for (key, replacement) in invalid {
            let bad = first.replacingOccurrences(of: key, with: replacement)
            #expect(throws: ConfigIssue.self) { try document("[\(bad)]") }
        }
        for input in ["null", "{}", "[\(first),]", "[\(first),\(first)]", "[\(first) \(first)]"] {
            #expect(throws: ConfigIssue.self) { try document(input) }
        }
        let many = (0..<33).map { first.replacingOccurrences(of: "desk", with: "id\($0)") }
        #expect(try document("[" + many.dropLast().joined(separator: ",") + "]").rules.count == 32)
        #expect(throws: ConfigIssue.self) { try document("[" + many.joined(separator: ",") + "]") }
    }

    @Test func reportsConflictAtSecondActionAndRejectsInvalidEdits() throws {
        let second = first.replacingOccurrences(of: "desk", with: "other")
            .replacingOccurrences(of: "standard", with: "off")
        let issue = try #require(throws: ConfigIssue.self) { try document("[\n    \(first),\n    \(second)\n  ]") }
        #expect(issue.path == "rules[1].set.mode")
        #expect(issue.line == 5 && issue.column > 1)
        let doc = try document("[\(first)]")
        var change = doc.rules
        change[0].set.strategy = "systemDisableSleep"
        #expect(throws: ConfigIssue.self) { try doc.replacingRules(change) }
    }
}

extension ConfigDocumentTests {
    @Test func ruleShapeChangesPreserveNeighboringComments() throws {
        let commented = first.replacingOccurrences(of: #""power":"ac""#,
                                                   with: #""power" : /* AC */ "ac""#)
        let doc = try document("[\(commented)]")
        var rule = try #require(doc.rules.first)
        rule.when.locked = nil
        rule.when.lidClosed = true
        rule.set = .init(keepDisplayAwake: false)
        let updated = try doc.replacingRules([rule])
        #expect(updated.rules == [rule])
        let text = String(decoding: updated.data, as: UTF8.self)
        #expect(text.contains("/* keep this */"))
        #expect(text.contains(#""power" : /* AC */ "ac""#))
        rule.when = .init(externalDisplays: "none")
        #expect(try updated.replacingRules([rule]).rules == [rule])
    }
}
