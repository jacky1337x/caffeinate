import Foundation
import Testing

struct WorkDisplayConfigurationTests {
    private let legacy = #"""
    {
      "version": 1,
      "power": {"keepAwake": true, "keepDisplayAwake": false, "autoRevertOnBattery": true},
      "clamshell": {"enabled": true, "displayPreset": "keep-alive", "strategy": "virtualDisplayOnLock"},
      "network": {"lan": {"enabled": false}, "relay": {"enabled": false}},
      "interfaces": {"cli": true, "mcp": false},
      "rules": [ /* original */ {"id":"desk", "enabled":true, "priority":90,
        "when":{"power":"ac"}, "set":{"mode":"standard"}} ] // retain this
    }
    """#

    private let studio = #"""
    {
      "id": "ac9a283e-cfa3-45fd-87ae-209d390287ec", "serial": 1001,
      "name": /* 原名 */ "Studio",
      "width": 3840, "height": 2160, "hiDPI": true,
      "refreshRate": 60, "rotation": 0, "placement": "right"
    }
    """#

    private func document(_ displays: String) throws -> ConfigDocument {
        let text = legacy.replacingOccurrences(of: #""version": 1,"#, with: """
        "version": 1,
          "workDisplays": \(displays),
        """)
        let input = "\u{feff}" + text.replacingOccurrences(of: "\n", with: "\r\n")
        return try ConfigDocument(data: Data(input.utf8))
    }

    @Test func optionalListAndRuleEditsAreIndependent() throws {
        let old = try ConfigDocument(data: Data(legacy.utf8))
        #expect(old.workDisplays.isEmpty)
        #expect(try old.replacingWorkDisplays([]).data == old.data)
        let profiles = try document("[\(studio)]").workDisplays
        let created = try old.replacingWorkDisplays(profiles)
        #expect(created.workDisplays == profiles && created.rules == old.rules)
        #expect(created.values == old.values)
        #expect(throws: ConfigIssue.self) { try created.updating(["workDisplays[0].name": "Other"]) }

        var rules = old.rules
        rules[0].when.locked = true
        let edited = try created.replacingRules(rules)
        #expect(edited.workDisplays == profiles && edited.rules == rules)
        let cleared = try edited.replacingWorkDisplays([])
        #expect(cleared.workDisplays.isEmpty && cleared.rules == rules)
        #expect(String(decoding: cleared.data, as: UTF8.self).contains("// retain this"))
        #expect(try cleared.replacingWorkDisplays(profiles).workDisplays == profiles)
    }

    @Test func renameOnlyReplacesTheEscapedNameToken() throws {
        let other = studio.replacingOccurrences(of: "ac9a283e", with: "bc9a283e")
            .replacingOccurrences(of: "1001", with: "1002")
            .replacingOccurrences(of: "Studio", with: "Portrait")
        let list = "[\(studio), // next display\n\(other)]"
        let original = try document(list)
        var profiles = original.workDisplays
        profiles[0].name = #"副屏 "A" \ 使用者 // path /* note */"#
        let updated = try original.replacingWorkDisplays(profiles)
        let expected = try document(list.replacingOccurrences(of: #""Studio""#,
            with: #""副屏 \"A\" \\ 使用者 // path /* note */""#))
        #expect(updated.workDisplays == profiles)
        #expect(updated.data == expected.data)
        let remaining = try updated.replacingWorkDisplays([profiles[1]])
        #expect(remaining.workDisplays == [profiles[1]])
        #expect(remaining.data == (try document("[ // next display\n\(other)]")).data)
        #expect(try updated.replacingWorkDisplays([profiles[0]]).workDisplays == [profiles[0]])
    }

    @Test func strictDocumentTypesAndLocatedErrors() throws {
        let invalid: [(String, String, [String])] = [
            ("id", #""ac9a283e-cfa3-45fd-87ae-209d390287ec""#, ["null", #""bad""#, #""00000000-0000-0000-0000-000000000000""#]),
            ("serial", "1001", ["0", "1", "-1", "4294967296", "1.5", #""2""#]),
            ("name", #""Studio""#, ["true", #""""#, #""leading ""#, #""\ninside""#, "\"\(String(repeating: "屏", count: 41))\""]),
            ("width", "3840", ["479", "8193", "03840", #""3840""#]),
            ("height", "2160", ["0", "8194", "2160.0", "false"]),
            ("hiDPI", "true", ["1", #""true""#]),
            ("refreshRate", "60", ["0", "59", "145", #""60""#]),
            ("rotation", "0", ["1", "360", #""90""#]),
            ("placement", #""right""#, [#""mirror""#, "0"])
        ]
        for (field, token, replacements) in invalid {
            let key = "\"\(field)\": " + (field == "name" ? "/* 原名 */ " : "")
            for replacement in replacements {
                let object = studio.replacingOccurrences(of: key + token, with: key + replacement)
                let error = try #require(throws: ConfigIssue.self) { try document("[\(object)]") }
                #expect(error.path == "workDisplays[0].\(field)")
                #expect(error.line > 1 && error.column > 1)
            }
        }
        let oddWidth = studio.replacingOccurrences(of: "3840", with: "3841")
        let scalingError = try #require(throws: ConfigIssue.self) { try document("[\(oddWidth)]") }
        #expect(scalingError.path == "workDisplays[0].hiDPI")
        for list in ["null", "{}", "[\(studio),]", "[\(studio.dropLast()), \"mounted\":true}]",
                     "[\(studio.dropLast()), \"serial\":123}]",
                     "[\(studio.replacingOccurrences(of: #""serial": 1001,"#, with: ""))]"] {
            #expect(throws: ConfigIssue.self) { try document(list) }
        }
    }

    @Test func identityAndCapacityAreCheckedOnReadAndWrite() throws {
        let original = try document("[\(studio)]")
        let first = try #require(original.workDisplays.first)
        let sameID = studio.replacingOccurrences(of: first.id.uuidString.lowercased(), with: first.id.uuidString)
            .replacingOccurrences(of: "1001", with: "1002")
        let sameSerial = studio.replacingOccurrences(of: "ac9a283e", with: "bc9a283e")
        for (duplicate, field) in [(sameID, "id"), (sameSerial, "serial")] {
            let error = try #require(throws: ConfigIssue.self) { try document("[\(studio),\(duplicate)]") }
            #expect(error.path == "workDisplays[1].\(field)")
            let repeated = try document("[\(duplicate)]").workDisplays
            #expect(throws: ConfigIssue.self) { try original.replacingWorkDisplays([first] + repeated) }
        }
        let many = (2...18).map {
            WorkDisplayProfile(id: UUID(), serial: UInt32($0), name: "Screen \($0)", width: 480, height: 480,
                               refreshRate: 30, hiDPI: false, rotation: 0, placement: .automatic)
        }
        let limit = Array(many.prefix(16))
        #expect(try original.replacingWorkDisplays(limit).workDisplays == limit)
        #expect(throws: ConfigIssue.self) { try original.replacingWorkDisplays(many) }
        let oversized = String(decoding: try JSONEncoder().encode(many), as: UTF8.self)
        #expect(throws: ConfigIssue.self) { try document(oversized) }
    }

    @Test func outputSizeAndModeLimits() throws {
        let doc = try document("[\(studio)]")
        var profile = WorkDisplayProfile(id: UUID(), serial: .max, name: String(repeating: "屏", count: 40),
                                         width: 8192, height: 4096, refreshRate: 144, hiDPI: true,
                                         rotation: 270, placement: .mirrorMain)
        #expect(try doc.replacingWorkDisplays([profile]).workDisplays == [profile])
        #expect(profile.outputWidth == 4096 && profile.outputHeight == 8192)
        #expect(profile.logicalWidth == 2048 && profile.logicalHeight == 4096)
        profile.height += 2
        #expect(throws: ConfigIssue.self) { try doc.replacingWorkDisplays([profile]) }
        profile.height = 481
        #expect(throws: ConfigIssue.self) { try doc.replacingWorkDisplays([profile]) }
        profile.hiDPI = false
        profile.rotation = 180
        #expect(profile.logicalWidth == 8192 && profile.logicalHeight == 481)
        #expect(try doc.replacingWorkDisplays([profile]).workDisplays == [profile])
        profile.refreshRate = 0
        #expect(throws: ConfigIssue.self) { try doc.replacingWorkDisplays([profile]) }
    }

    @Test func staleSaveAndRollbackProtectTheFullExampleFile() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sample = try ConfigDocument(data: Data(contentsOf: root.appending(path: "docs/examples/config.jsonc")))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = ConfigFile(url: directory.appending(path: "config.jsonc"))
        try file.createIfNeeded(sample)
        #expect(!sample.workDisplays.isEmpty && !sample.rules.isEmpty)
        let deleted = try file.saveWorkDisplays([], expectedRevision: sample.revision)
        #expect(deleted.workDisplays.isEmpty && deleted.rules == sample.rules)
        let proposal = try file.rollbackCandidate()
        #expect(proposal.data == sample.data)
        let restored = try file.rollback(expectedRevision: deleted.revision, expectedCandidate: proposal.revision)
        #expect(restored.data == sample.data)
        #expect(try file.readLastGood().data == sample.data)
        #expect(try file.rollbackCandidate().data == deleted.data)

        let edited = Data("// editor\n".utf8) + restored.data
        try edited.write(to: file.url, options: .atomic)
        #expect(throws: ConfigFileError.conflict) {
            try file.saveWorkDisplays([], expectedRevision: restored.revision)
        }
        #expect(throws: ConfigFileError.conflict) {
            try file.rollback(expectedRevision: restored.revision, expectedCandidate: deleted.revision)
        }
        #expect(try file.read().data == edited)
        #expect(try file.readLastGood().data == sample.data)
    }
}
