import Foundation
import Security

/// Inspect an installed copy independently of the source tree it was built from.
@main
struct Probe {
    private static func fail(_ reason: String) -> Never {
        fflush(nil)
        FileHandle.standardError.write(Data("Service preflight failed: \(reason)\n".utf8))
        exit(1)
    }

    private static func item(_ root: URL, _ path: String) -> URL {
        let url = root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path),
              url.resolvingSymlinksInPath().path == url.path else {
            fail("Missing or redirected bundle item \(path)")
        }
        return url
    }

    private static func plist(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let result = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              !result.isEmpty else { fail("Invalid property list \(url.path)") }
        return result
    }

    private static func metadata(_ app: URL, executable: String, identifier: String) -> [String: Any] {
        let info = plist(item(app, "Contents/Info.plist"))
        for (key, value) in ["CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en",
                             "CFBundleExecutable": executable, "CFBundleIdentifier": identifier,
                             "DTPlatformName": "macosx"] {
            guard info[key] as? String == value else { fail("\(executable) expected \(key) = \(value)") }
        }
        guard info["LSUIElement"] as? Bool == true,
              (info["NSBonjourServices"] as? [String])?.contains("_caffeinate._tcp") == true,
              let description = info["NSLocalNetworkUsageDescription"] as? String, !description.isEmpty
        else { fail("\(executable) has invalid menu bar or local network metadata") }
        return info
    }

    private static func validateJob(_ app: URL, program: String) {
        let name = SessionEndpoint.production.name
        let job = plist(item(app, "Contents/Library/LaunchAgents/\(name).plist"))
        let expected: [String: Any] = [
            "Label": name, "BundleProgram": program, "MachServices": [name: true],
            "LimitLoadToSessionType": "Aqua", "RunAtLoad": false, "KeepAlive": false, "ExitTimeOut": 120
        ]
        // Compare typed values. In particular, launchd does not treat integers
        // or strings as substitutes for plist booleans.
        func encode(_ value: Any) -> Data? {
            try? PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
        }
        for (key, value) in expected {
            guard let actual = job[key], encode(actual) == encode(value)
            else { fail("Unexpected LaunchAgent \(key)") }
        }
        let extra = Set(job.keys).subtracting(expected.keys)
        if !extra.isEmpty { fail("Unrecognized LaunchAgent keys \(extra.sorted())") }
    }

    private static func resources(_ app: URL, _ agent: URL) {
        let schema = "Contents/Resources/config.schema.json"
        guard let data = try? Data(contentsOf: item(app, schema)),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
              (try? Data(contentsOf: item(agent, schema))) == data else { fail("Invalid or mismatched schema") }
        for lang in ["en", "zh-Hans", "zh-Hant"] {
            let folder = "\(lang).lproj"
            for table in ["\(folder)/InfoPlist.strings", "\(folder)/Localizable.strings",
                          "CaffeinateCore_CaffeinateCore.bundle/Contents/Resources/\(folder)/Localizable.strings"] {
                let path = "Contents/Resources/" + table
                let main = plist(item(app, path))
                guard let strings = main as? [String: String], strings == plist(item(agent, path)) as? [String: String]
                else { fail("Localization mismatch in \(table)") }
            }
        }
    }

    private static func requirement(_ expression: String) -> SecRequirement {
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess,
              let result else { fail("Invalid code signing requirement") }
        return result
    }

    private static func signature(_ url: URL, identifier: String?, distribution: inout [String]) -> String? {
        let name = url.lastPathComponent
        var code: SecStaticCode?
        var raw: CFDictionary?
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, strict.union(.noNetworkAccess), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess,
              let info = raw as? [String: Any], let bits = info[kSecCodeInfoFlags as String] as? UInt32
        else { fail("Invalid code signature or sealed resources in \(name)") }
        let flags = SecCodeSignatureFlags(rawValue: bits)
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let identifier {
            guard info[kSecCodeInfoIdentifier as String] as? String == identifier,
                  let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
                fail("Unexpected signing identity in \(name)")
            }
            // The standalone probe is ad hoc. For a team-signed bundle compare
            // the two actual teams below, never the developer's team to the probe.
            if flags.contains(.adhoc) {
                guard let pin = try? SessionPeer.requirement(for: url, identifier: identifier),
                      SecStaticCodeCheckValidity(code, .noNetworkAccess, requirement(pin)) == errSecSuccess
                else { fail("XPC signing requirement failed for \(name)") }
            }
        }
        // Apple TN3127 describes the Developer ID Application chain.
        let developerID = requirement("""
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
            """)
        var missing: [String] = []
        if CommandLine.arguments[2] == "distribution", team == nil || SecStaticCodeCheckValidity(code, .noNetworkAccess, developerID) != errSecSuccess {
            missing.append("Developer ID Application")
        }
        if !flags.contains(.runtime) { missing.append("Hardened Runtime") }
        if CommandLine.arguments[2] == "distribution", info[kSecCodeInfoTimestamp as String] == nil { missing.append("secure timestamp") }
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        if let debug = entitlements?["com.apple.security.get-task-allow"], debug as? Bool != false {
            missing.append("remove get-task-allow")
        }
        if !missing.isEmpty { distribution.append("\(name): " + missing.joined(separator: ", ")) }
        print("\(name) signature verified (\(flags.contains(.adhoc) ? "ad hoc" : "certificate"))")
        return team
    }

    static func main() {
        guard CommandLine.arguments.count == 3 else { fail("Use scripts/check-service-bundle.sh") }
        let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let nested = "Contents/Helpers/CaffeinateService.app"
        let agent = item(app, nested)
        let cli = item(app, "Contents/MacOS/caff")
        let mainID = SessionEndpoint.production.appIdentifier
        let agentID = SessionEndpoint.production.serviceIdentifier
        let mainInfo = metadata(app, executable: "Caffeinate", identifier: mainID)
        let agentInfo = metadata(agent, executable: "CaffeinateService", identifier: agentID)
        for key in ["CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"] {
            guard let value = mainInfo[key] as? String, !value.isEmpty, value == agentInfo[key] as? String
            else { fail("The app and service disagree on \(key)") }
        }
        let program = nested + "/Contents/MacOS/CaffeinateService"
        validateJob(app, program: program)
        for binary in [item(app, "Contents/MacOS/Caffeinate"), item(app, program), cli] {
            let lipo = Process()
            lipo.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
            lipo.arguments = [binary.path, "-verify_arch", "arm64"]
            do { try lipo.run() } catch { fail("Could not run lipo to inspect executable architectures") }
            lipo.waitUntilExit()
            guard lipo.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: binary.path)
            else { fail("Missing arm64 executable \(binary.lastPathComponent)") }
        }
        resources(app, agent)
        var issues: [String] = []
        let team = signature(app, identifier: mainID, distribution: &issues)
        guard signature(agent, identifier: agentID, distribution: &issues) == team,
              signature(cli, identifier: nil, distribution: &issues) == team
        else { fail("Signing team mismatch between the app, service and CLI") }
        let mode = CommandLine.arguments[2]
        if mode != "local", !issues.isEmpty { fail("Missing prerequisites (\(mode))\n" + issues.joined(separator: "\n")) }
        print("Local service bundle checks passed. No service was started or registered.")
        if mode == "distribution" {
            print("Local Developer ID prerequisites passed. Notarization and Gatekeeper acceptance are unverified.")
        }
    }
}
