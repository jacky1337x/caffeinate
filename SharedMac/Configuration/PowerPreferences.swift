import Foundation
import CryptoKit
import CaffeinateCore

/// The portable file never contains an authorization, a deadline or a command.
struct PowerPreferences: Equatable, Sendable {
    let mode: AwakeMode
    let clamshellEnabled: Bool
    let strategy: ClamshellStrategy
    let display: Bool
    let battery: Bool
    let lan: Bool
    let relay: Bool
    let cli: Bool
    let mcp: Bool
    let performance: Bool
    let tasks: Bool

    init(_ document: ConfigDocument) {
        let values = document.values
        clamshellEnabled = values["clamshell.enabled"] == "true"
        mode = values["power.keepAwake"] != "true" ? .off : (clamshellEnabled ? .clamshellShield : .standard)
        strategy = values["clamshell.strategy"] == "virtualDisplayAlways" ? .virtualDisplayAlways : .virtualDisplayOnLock
        display = values["power.keepDisplayAwake"] == "true"
        battery = values["power.autoRevertOnBattery"] != "false"
        lan = values["network.lan.enabled"] == "true"
        relay = values["network.relay.enabled"] == "true"
        cli = values["interfaces.cli"] == "true"
        mcp = values["interfaces.mcp"] == "true"
        performance = values["monitoring.performance"] == "true"
        tasks = values["monitoring.tasks"] == "true"
    }

    static func modeChanges(_ mode: AwakeMode) -> [String: String] {
        var changes = ["power.keepAwake": String(mode != .off)]
        if mode != .off { changes["clamshell.enabled"] = String(mode == .clamshellShield) }
        return changes
    }

    static func migrate(_ defaults: UserDefaults) throws -> ConfigDocument {
        let mode = defaults.string(forKey: "caffeinate.awakeMode").flatMap(AwakeMode.init(rawValue:))
        let strategy = defaults.string(forKey: "caffeinate.clamshellStrategy").flatMap(ClamshellStrategy.init(rawValue:))
        return try initial(
            mode: defaults.object(forKey: "caffeinate.expiresAt") == nil ? (mode ?? .clamshellShield) : .off,
            strategy: strategy ?? .virtualDisplayOnLock,
            display: defaults.bool(forKey: "caffeinate.keepDisplayAwake"),
            battery: defaults.object(forKey: "caffeinate.autoRevertOnBattery") as? Bool ?? true,
            lan: defaults.object(forKey: "caffeinate.lanServerEnabled") as? Bool ?? true
        )
    }

    static func initial(mode: AwakeMode = .clamshellShield, strategy: ClamshellStrategy = .virtualDisplayOnLock,
                        display: Bool = false, battery: Bool = true, lan: Bool = true) throws -> ConfigDocument {
        let portable = strategy.usesSystemDisableSleep ? ClamshellStrategy.virtualDisplayOnLock : strategy
        let template = """
        {
          // Caffeinate preferences. Timers and pairing data stay outside this file.
          "$schema": "./config.schema.json",
          "version": 1,
          "power": {
            "keepAwake": \(mode != .off),
            "keepDisplayAwake": \(display),
            "autoRevertOnBattery": \(battery)
          },
          "clamshell": {
            "enabled": \(mode == .clamshellShield),
            "strategy": "\(portable.rawValue)",
            "displayPreset": "keep-alive"
          },
          "network": {
            "lan": { "enabled": \(lan) },
            // Paired devices can use the built-in relay when direct connections fail.
            "relay": { "enabled": \(lan) }
          },
          "rules": [],
          "workDisplays": [],
          "monitoring": { "performance": false, "tasks": false },
          "interfaces": {
            "cli": true,
            "mcp": false
          }
        }

        """
        return try ConfigDocument(data: Data(template.utf8))
    }
}

extension ConfigFile {
    /// Only update exact, unmodified copies of previously shipped schemas.
    /// Never fetch the document's schema URL or replace a custom schema.
    func installSchemaIfMissing() throws {
        let target = url.deletingLastPathComponent().appendingPathComponent("config.schema.json")
        let source = Bundle.main.url(forResource: "config.schema", withExtension: "json")
            ?? Bundle.main.executableURL?.deletingLastPathComponent()
                .appendingPathComponent("Caffeinate.app/Contents/Resources/config.schema.json")
        guard let source, FileManager.default.fileExists(atPath: source.path) else { return }
        if FileManager.default.fileExists(atPath: target.path) {
            let knownSchemas = [
                2069: "e65cf19cc58acb06db3aad99822635dc830b201014f54ed993131849ddc201f8",
                3551: "12abba58197dd28ff32f77b02d8a9600b702195a2df1aecdc446fcb2ed342692",
                4682: "540ca799b0c25a10e50c780f297e2e328f8e730e887d1501de918892e94a36b0",
                4965: "f4b6193271d71cafb9a71de585f3ac29c8c71eaf64291c495d6f9fdba85f48a4"
            ]
            let attributes = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, let original = knownSchemas[size],
                  let old = try? Data(contentsOf: target),
                  SHA256.hash(data: old).map({ String(format: "%02x", $0) }).joined() == original else { return }
            try Data(contentsOf: source).write(to: target, options: .atomic)
        } else {
            try FileManager.default.copyItem(at: source, to: target)
        }
    }
}
