import Foundation
import MachO
import Security

/// Inspect an installed copy independently of the source tree it was built from.
@main
struct Probe {
    private static let minimumMacOS: UInt32 = 14
    private static let cliID = "com.caffeinate.cli"

    private struct Signer: Equatable {
        let team: String?
        let adHoc: Bool
    }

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
                             "DTPlatformName": "macosx", "LSMinimumSystemVersion": "\(minimumMacOS).0"] {
            guard info[key] as? String == value else { fail("\(executable) expected \(key) = \(value)") }
        }
        guard info["CFBundleSupportedPlatforms"] as? [String] == ["MacOSX"],
              info["LSMinimumSystemVersionByArchitecture"] == nil
        else { fail("Unexpected platform or per-architecture minimum in \(executable)") }
        guard info["LSUIElement"] as? Bool == true,
              (info["NSBonjourServices"] as? [String])?.contains("_caffeinate._tcp") == true,
              let description = info["NSLocalNetworkUsageDescription"] as? String, !description.isEmpty
        else { fail("\(executable) has invalid menu bar or local network metadata") }
        return info
    }

    // The shipped package contains only thin Apple Silicon executables. Check
    // the actual deployment target on all three, including the plist-less CLI.
    private static func executable(_ url: URL) {
        let name = url.lastPathComponent
        let headerSize = MemoryLayout<mach_header_64>.size
        guard FileManager.default.isExecutableFile(atPath: url.path),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= headerSize
        else { fail("Missing executable \(name)") }
        data.withUnsafeBytes { bytes in
            let header = bytes.loadUnaligned(as: mach_header_64.self)
            guard header.magic == MH_MAGIC_64, header.cputype == CPU_TYPE_ARM64,
                  header.cpusubtype == CPU_SUBTYPE_ARM64_ALL, header.filetype == MH_EXECUTE,
                  header.sizeofcmds <= bytes.count - headerSize else { fail("Expected arm64 executable in \(name)") }
            var offset = headerSize
            let end = offset + Int(header.sizeofcmds)
            var version: build_version_command?
            for _ in 0..<header.ncmds {
                guard end - offset >= MemoryLayout<load_command>.size else { fail("Truncated load command in \(name)") }
                let command = bytes.loadUnaligned(fromByteOffset: offset, as: load_command.self)
                guard command.cmdsize >= MemoryLayout<load_command>.size, command.cmdsize <= end - offset
                else { fail("Invalid load command in \(name)") }
                if command.cmd == LC_BUILD_VERSION {
                    guard version == nil, command.cmdsize >= MemoryLayout<build_version_command>.size
                    else { fail("Invalid build version in \(name)") }
                    version = bytes.loadUnaligned(fromByteOffset: offset, as: build_version_command.self)
                }
                offset += Int(command.cmdsize)
            }
            guard offset == end, let version, version.platform == PLATFORM_MACOS,
                  version.minos == minimumMacOS << 16 else { fail("Expected macOS \(minimumMacOS).0 in \(name)") }
        }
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

    private static func checkEntitlements(_ raw: Any?, identifier: String, adHoc: Bool, mode: String) {
        // A locally re-signed download can omit all entitlements. Accept only
        // the values added by our targets, with no runtime exceptions.
        guard let raw else { return }
        guard let entries = raw as? [String: Any] else { fail("Malformed entitlements in \(identifier)") }
        for (key, value) in entries {
            switch key {
            case "com.apple.security.app-sandbox" where identifier == SessionEndpoint.production.appIdentifier:
                if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), value as? Bool == false { continue }
            case "com.apple.application-identifier" where adHoc && identifier == cliID:
                if value as? String == cliID { continue }
            case "com.apple.security.get-task-allow":
                if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
                   mode == "local" || value as? Bool == false { continue }
            default: break
            }
            fail("Unexpected entitlement \(key) in \(identifier)")
        }
    }

    private static func signature(_ url: URL, identifier: String, mode: String) -> Signer {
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
        let adHoc = flags.contains(.adhoc)
        let actual = info[kSecCodeInfoIdentifier as String] as? String
        // Xcode gives its ad hoc command-line tool a UUID-derived identifier.
        let xcodeCLI = adHoc && identifier == cliID && actual?.wholeMatch(of: /caff-[0-9a-fA-F]{40}/) != nil
        guard actual == identifier || xcodeCLI,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            fail("Unexpected signing identity in \(name)")
        }
        // The standalone probe is ad hoc. For a team-signed bundle compare
        // the actual teams below, never the developer's team to the probe.
        if adHoc && identifier != cliID {
            guard let pin = try? SessionPeer.requirement(for: url, identifier: identifier),
                  SecStaticCodeCheckValidity(code, .noNetworkAccess, requirement(pin)) == errSecSuccess
            else { fail("XPC signing requirement failed for \(name)") }
        }
        checkEntitlements(info[kSecCodeInfoEntitlementsDict as String], identifier: identifier, adHoc: adHoc, mode: mode)
        if mode != "local" && !flags.contains(.runtime) { fail("Missing Hardened Runtime in \(name)") }
        // Apple TN3127 describes the Developer ID Application chain.
        let developerID = requirement("""
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
            """)
        if mode == "distribution" {
            guard !adHoc, let team, !team.isEmpty,
                  SecStaticCodeCheckValidity(code, .noNetworkAccess, developerID) == errSecSuccess
            else { fail("Missing Developer ID Application signature in \(name)") }
            guard info[kSecCodeInfoTimestamp as String] != nil else { fail("Missing secure timestamp in \(name)") }
        }
        print("\(name) signature verified (\(adHoc ? "ad hoc" : "certificate"))")
        return Signer(team: team, adHoc: adHoc)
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
        for key in ["CFBundleVersion", "CFBundleShortVersionString"] {
            guard let value = mainInfo[key] as? String, !value.isEmpty, value == agentInfo[key] as? String
            else { fail("The app and service disagree on \(key)") }
        }
        let program = nested + "/Contents/MacOS/CaffeinateService"
        validateJob(app, program: program)
        for binary in [item(app, "Contents/MacOS/Caffeinate"), item(app, program), cli] {
            executable(binary)
        }
        resources(app, agent)
        let mode = CommandLine.arguments[2]
        let signer = signature(app, identifier: mainID, mode: mode)
        guard signature(agent, identifier: agentID, mode: mode) == signer,
              signature(cli, identifier: cliID, mode: mode) == signer
        else { fail("Signing type or team mismatch between the app, service and CLI") }
        print("Local service bundle checks passed. No service was started or registered.")
        if mode == "distribution" {
            print("Local Developer ID prerequisites passed. Notarization and Gatekeeper acceptance are unverified.")
        }
    }
}
