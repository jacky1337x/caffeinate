import Foundation
import Testing

struct LocalizationTests {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test(arguments: [
        "SharedUI/Resources", "Packages/CaffeinateCore/Sources/CaffeinateCore/Resources",
        "Apps/CaffeinateMac/Resources", "Apps/CaffeinateiOS/Resources"
    ])
    func translationsMatchEnglish(directory: String) throws {
        let isPermissions = directory.hasPrefix("Apps/")
        let table = isPermissions ? "InfoPlist" : "Localizable"
        let base = root.appending(path: directory)
        func read(_ language: String) throws -> [String: String] {
            let url = base.appending(path: "\(language).lproj/\(table).strings")
            let data = try Data(contentsOf: url)
            return try PropertyListDecoder().decode([String: String].self, from: data)
        }
        let english = try read("en")
        #expect(!english.isEmpty)
        for language in ["zh-Hans", "zh-Hant"] {
            let strings = try read(language)
            #expect(Set(strings.keys) == Set(english.keys))
            for (key, value) in english {
                let localized = try #require(strings[key])
                #expect(!localized.isEmpty)
                #expect(value.components(separatedBy: "%@").count == localized.components(separatedBy: "%@").count,
                        "Check placeholders in \(language) for \(key)")
            }
        }
        if isPermissions {
            let url = base.deletingLastPathComponent().appending(path: "Info.plist")
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
            for (key, value) in english { #expect(info?[key] as? String == value) }
        }
    }
}
