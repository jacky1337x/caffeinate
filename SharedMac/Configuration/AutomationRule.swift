import CaffeinateCore
import Foundation

/// A rule contributes values only while all its conditions hold. No condition
/// can submit a one-shot command, disable a safety check, or request pmset.
struct AutomationRule: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var enabled: Bool
    var priority: Int
    var when: Conditions
    var set: Actions

    struct Conditions: Codable, Sendable, Equatable {
        var power: String? = nil
        var locked: Bool? = nil
        var lidClosed: Bool? = nil
        var externalDisplays: String? = nil

        /// A missing observation is not evidence that the condition is false
        /// (in particular, an unsuccessful display enumeration is not zero).
        func matches(_ facts: Conditions) -> Bool {
            (power == nil || power == facts.power)
                && (locked == nil || locked == facts.locked)
                && (lidClosed == nil || lidClosed == facts.lidClosed)
                && (externalDisplays == nil || externalDisplays == facts.externalDisplays)
        }

        func overlaps(_ other: Conditions) -> Bool {
            (power == nil || other.power == nil || power == other.power)
                && (locked == nil || other.locked == nil || locked == other.locked)
                && (lidClosed == nil || other.lidClosed == nil || lidClosed == other.lidClosed)
                && (externalDisplays == nil || other.externalDisplays == nil || externalDisplays == other.externalDisplays)
        }
    }

    struct Actions: Codable, Sendable, Equatable {
        var mode: String? = nil
        var keepDisplayAwake: Bool? = nil
        var strategy: String? = nil

        fileprivate func conflict(with other: Actions) -> String? {
            if let mode, let right = other.mode, mode != right { return "mode" }
            if let keepDisplayAwake, let right = other.keepDisplayAwake, keepDisplayAwake != right { return "keepDisplayAwake" }
            if let strategy, let right = other.strategy, strategy != right { return "strategy" }
            return nil
        }
    }

    /// Also called on in-memory edits before serializing them into JSONC.
    static func validate(_ rules: [Self]) throws {
        func issue(_ path: String, _ reason: String) -> ConfigIssue {
            ConfigIssue(path: path, line: 1, column: 1, reason: reason)
        }
        guard rules.count <= 32 else {
            throw issue("rules", String(localized: "Use an array of up to 32 automation rules."))
        }
        var ids = Set<String>()
        for (index, rule) in rules.enumerated() {
            let path = "rules[\(index)]"
            guard (1...48).contains(rule.id.utf8.count),
                  rule.id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw issue(path + ".id", String(localized: "Use 1–48 letters (A–Z), digits, underscores or hyphens."))
            }
            guard ids.insert(rule.id).inserted else {
                throw issue(path + ".id", String(localized: "Give each rule a unique ID."))
            }
            guard (0...1000).contains(rule.priority) else {
                throw issue(path + ".priority", String(localized: "Use an integer from 0 to 1000."))
            }
            guard rule.when != Conditions(), rule.set != Actions() else {
                throw issue(path, String(localized: "Choose at least one condition and one action."))
            }
            let valid = [rule.when.power.map { ["ac", "battery"].contains($0) },
                         rule.when.externalDisplays.map { ["none", "connected"].contains($0) },
                         rule.set.mode.map { AwakeMode(rawValue: $0) != nil },
                         rule.set.strategy.map { ["virtualDisplayOnLock", "virtualDisplayAlways"].contains($0) }]
            guard !valid.contains(false) else {
                throw issue(path, String(localized: "Choose a supported condition or action."))
            }
            guard rule.enabled else { continue }
            for prior in rules[..<index] where prior.enabled && prior.priority == rule.priority {
                if prior.when.overlaps(rule.when), let field = prior.set.conflict(with: rule.set) {
                    let reason = String(localized: "Rules \(prior.id) and \(rule.id) conflict on \(field). Change a priority or condition.")
                    throw issue(path + ".set." + field, reason)
                }
            }
        }
    }
}
