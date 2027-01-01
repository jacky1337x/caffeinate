import CaffeinateCore
import Foundation

/// Rules are pure contributions, never writes to the baseline preferences.
/// A manual selection masks the current winner for that setting only until
/// the winner stops matching or is edited. A timer masks only the mode.
struct AutomationPolicy: Equatable {
    enum Field: String { case mode, strategy, keepDisplayAwake }
    private var winners: [Field: AutomationRule] = [:]
    private var manual: [Field: AutomationRule] = [:]
    private(set) var matchedIDs: [String] = []
    private(set) var sources: [String: String] = [:]
    private(set) var mode: AwakeMode?
    private(set) var strategy: ClamshellStrategy?
    private(set) var display: Bool?

    mutating func override(_ field: Field) {
        manual[field] = winners[field]
    }

    mutating func evaluate(_ rules: [AutomationRule], on sample: SystemTelemetry,
                           timed: Bool, advanced: Bool, paused: Bool) {
        let facts = AutomationRule.Conditions(
            power: sample.powerSourceKnown ? (sample.isOnACPower ? "ac" : "battery") : nil,
            locked: sample.lockStateKnown ? sample.isScreenLocked : nil,
            lidClosed: sample.lidStateKnown ? sample.isClamshellClosed : nil,
            externalDisplays: sample.externalDisplays.map { $0.isEmpty ? "none" : "connected" }
        )
        let matches = rules.filter { $0.enabled && $0.when.matches(facts) }.sorted {
            $0.priority == $1.priority ? $0.id < $1.id : $0.priority > $1.priority
        }
        matchedIDs = matches.map(\.id)
        winners[.mode] = matches.first { $0.set.mode != nil }
        winners[.strategy] = matches.first { $0.set.strategy != nil }
        winners[.keepDisplayAwake] = matches.first { $0.set.keepDisplayAwake != nil }
        manual = manual.filter { winners[$0.key] == $0.value }

        var active = winners.filter { manual[$0.key] == nil }
        if timed { active[.mode] = nil }
        if advanced { active[.strategy] = nil }
        if paused { active.removeAll() }
        sources = Dictionary(uniqueKeysWithValues: active.map { ($0.key.rawValue, $0.value.id) })
        mode = active[.mode]?.set.mode.flatMap(AwakeMode.init(rawValue:))
        strategy = active[.strategy]?.set.strategy.flatMap(ClamshellStrategy.init(rawValue:))
        display = active[.keepDisplayAwake]?.set.keepDisplayAwake
    }

    func modeAfterTimer(base: AwakeMode) -> AwakeMode {
        guard manual[.mode] == nil else { return base }
        return winners[.mode]?.set.mode.flatMap(AwakeMode.init(rawValue:)) ?? base
    }
}
