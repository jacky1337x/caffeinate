import CaffeinateCore
import SwiftUI

struct AutomationView: View {
    let appState: AppState
    @State private var editor: RuleDraft?
    @State private var deletion: RuleDraft?
    @State private var failure: String?

    private var rules: [AutomationRule] { appState.automationRules }
    private var canEdit: Bool { appState.configuration?.revision != nil && appState.configuration?.problem == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if rules.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No rules yet"), systemImage: "bolt.fill")
                } description: {
                    Text(String(localized: "Start with a preset or create your own rule."))
                } actions: {
                    VStack(spacing: 16) {
                        newRule.buttonStyle(.borderedProminent).controlSize(.large)
                        VStack(alignment: .leading, spacing: 10) { presets }
                            .buttonStyle(.link)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 390)
            } else {
                Text(String(localized: "Higher priorities win for each setting. Timers and battery protection take precedence."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(rules.sorted { $0.priority > $1.priority }) { rule in
                    ruleCard(rule)
                }
            }
        }
        .disabled(!canEdit)
        .toolbar {
            if !rules.isEmpty {
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu(String(localized: "Presets")) { presets }.disabled(!canEdit)
                    newRule.disabled(!canEdit)
                }
            }
        }
        .sheet(item: $editor) { draft in
            RuleEditor(draft: draft, appState: appState)
        }
        .alert(String(localized: "Delete rule “\(deletion?.rule.id ?? "")”?"), isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { draft in
            Button(String(localized: "Delete"), role: .destructive) {
                save(draft, replacingWith: nil)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .alert(String(localized: "Automation"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private var newRule: some View {
        Button { create(.custom) } label: {
            Label(String(localized: "New Rule"), systemImage: "plus")
        }
        .help(String(localized: "New Rule"))
    }

    @ViewBuilder private var presets: some View {
        Button { create(.locked) } label: {
            Label(String(localized: "Protect a locked Mac on power"), systemImage: "lock.shield")
        }
        Button { create(.battery) } label: {
            Label(String(localized: "Turn off Keep Awake on battery"), systemImage: "battery.50percent")
        }
    }

    private func create(_ preset: RuleDraft.Preset) {
        guard let revision = appState.configuration?.revision else { return }
        editor = RuleDraft(rules: rules, revision: revision, preset: preset)
    }

    private func save(_ draft: RuleDraft, replacingWith rule: AutomationRule?) {
        do {
            try draft.commit(rule, to: appState)
        } catch {
            failure = (error as? ConfigIssue)?.reason ?? error.localizedDescription
        }
    }

    private func ruleCard(_ rule: AutomationRule) -> some View {
        let draft = RuleDraft(rules: rules, revision: appState.configuration?.revision ?? "", existing: rule)
        let matched = rule.enabled && appState.matchedRuleIDs.contains(rule.id)
        let controls = appState.ruleSources.values.contains(rule.id)
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle(rule.id, isOn: Binding(
                        get: { rule.enabled },
                        set: { enabled in
                            var changed = rule
                            changed.enabled = enabled
                            save(draft, replacingWith: changed)
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel(rule.id)
                    Text(verbatim: rule.id)
                        .font(.headline.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(rule.id)
                    Spacer()
                    Button(String(localized: "Edit")) { editor = draft }
                    Button(role: .destructive) { deletion = draft } label: {
                        Label(String(localized: "Delete"), systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .help(String(localized: "Delete"))
                }
                HStack(spacing: 12) {
                    if !rule.enabled {
                        Label(String(localized: "Disabled"), systemImage: "pause.circle")
                    } else if matched && controls {
                        Label(String(localized: "Matched"), systemImage: "checkmark.circle")
                            .foregroundStyle(CaffeinateTheme.secureGreen)
                    } else if matched {
                        Label(String(localized: "Overridden"), systemImage: "arrow.down.circle")
                    } else {
                        Label(String(localized: "Waiting"), systemImage: "clock")
                    }
                    Text(String(localized: "Priority \(String(rule.priority))"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Divider()
                Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text(String(localized: "When")).foregroundStyle(.secondary)
                        Text(conditions(rule.when)).fixedSize(horizontal: false, vertical: true)
                    }
                    GridRow {
                        Text(String(localized: "Then")).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            if let raw = rule.set.mode, let mode = AwakeMode(rawValue: raw) {
                                action("mode", value: mode.displayName, for: rule.id)
                            }
                            if let keepOn = rule.set.keepDisplayAwake {
                                action("keepDisplayAwake", value: keepOn ? String(localized: "Keep Display On")
                                       : String(localized: "Allow Display Sleep"), for: rule.id)
                            }
                            if let raw = rule.set.strategy, let strategy = ClamshellStrategy(rawValue: raw) {
                                action("strategy", value: strategy.displayName, for: rule.id)
                            }
                        }
                    }
                }
                .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func conditions(_ when: AutomationRule.Conditions) -> String {
        var labels: [String] = []
        if let power = when.power {
            labels.append(power == "ac" ? String(localized: "Power adapter") : String(localized: "Battery"))
        }
        if let locked = when.locked {
            labels.append(locked ? String(localized: "Locked") : String(localized: "Unlocked"))
        }
        if let closed = when.lidClosed {
            labels.append(closed ? String(localized: "Lid closed") : String(localized: "Lid open"))
        }
        if let external = when.externalDisplays {
            labels.append(external == "none" ? String(localized: "No external displays")
                          : String(localized: "External display connected"))
        }
        return labels.joined(separator: " · ")
    }

    private func action(_ key: String, value: String, for id: String) -> some View {
        HStack(spacing: 6) {
            Text(value)
            if appState.ruleSources[key] == id {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(CaffeinateTheme.shieldIndigo)
                    .accessibilityLabel(String(localized: "Controls this setting"))
                    .help(String(localized: "Controls this setting"))
            }
        }
    }
}

/// Keep the rules and their revision together until the edit or deletion is committed.
private struct RuleDraft: Identifiable {
    enum Preset { case custom, locked, battery }

    let id = UUID()
    let rules: [AutomationRule]
    let revision: String
    let originalID: String?
    let rule: AutomationRule

    init(rules: [AutomationRule], revision: String, existing: AutomationRule? = nil, preset: Preset = .custom) {
        self.rules = rules
        self.revision = revision
        originalID = existing?.id
        if let existing {
            rule = existing
            return
        }
        var proposed = AutomationRule(id: "", enabled: true, priority: 100, when: .init(), set: .init())
        switch preset {
        case .custom: break
        case .locked:
            proposed.id = "locked-on-ac"
            proposed.when.power = "ac"
            proposed.when.locked = true
            proposed.set.mode = AwakeMode.clamshellShield.rawValue
            proposed.set.keepDisplayAwake = false
            proposed.set.strategy = ClamshellStrategy.virtualDisplayOnLock.rawValue
        case .battery:
            proposed.id = "on-battery"
            proposed.when.power = "battery"
            proposed.set.mode = AwakeMode.off.rawValue
        }
        if !proposed.id.isEmpty {
            let prefix = proposed.id
            var suffix = 2
            while rules.contains(where: { $0.id == proposed.id }) {
                proposed.id = "\(prefix)-\(suffix)"
                suffix += 1
            }
        }
        rule = proposed
    }

    @MainActor func commit(_ replacement: AutomationRule?, to appState: AppState) throws {
        var next = rules
        if let index = next.firstIndex(where: { $0.id == originalID }) {
            if let replacement { next[index] = replacement } else { next.remove(at: index) }
        } else if let replacement {
            next.append(replacement)
        }
        try AutomationRule.validate(next)
        try appState.saveAutomationRules(next, expectedRevision: revision)
    }
}

private struct RuleEditor: View {
    let draft: RuleDraft
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var rule: AutomationRule
    @State private var priority: String
    @State private var failure: String?

    init(draft: RuleDraft, appState: AppState) {
        self.draft = draft
        self.appState = appState
        _rule = State(initialValue: draft.rule)
        _priority = State(initialValue: String(draft.rule.priority))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.originalID == nil ? String(localized: "New Rule") : String(localized: "Edit Rule"))
                .font(.title2.weight(.semibold))
                .padding(.horizontal, 20)
                .padding(.top, 16)
            Form {
                Section {
                    TextField(String(localized: "Rule ID"), text: $rule.id)
                        .font(.body.monospaced())
                    Text(String(localized: "Use 1–48 letters (A–Z), digits, hyphens or underscores."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Priority"), text: $priority)
                    Toggle(String(localized: "Enabled"), isOn: $rule.enabled)
                }
                Section(String(localized: "Match All Conditions")) {
                    Picker(String(localized: "Power Source"), selection: $rule.when.power) {
                        Text(String(localized: "Any")).tag(String?.none)
                        Text(String(localized: "Power adapter")).tag(String?.some("ac"))
                        Text(String(localized: "Battery")).tag(String?.some("battery"))
                    }
                    choices(String(localized: "Screen Lock"), selection: $rule.when.locked,
                            nilLabel: String(localized: "Any"), yes: String(localized: "Locked"), no: String(localized: "Unlocked"))
                    choices(String(localized: "Lid"), selection: $rule.when.lidClosed,
                            nilLabel: String(localized: "Any"), yes: String(localized: "Closed"), no: String(localized: "Open"))
                    Picker(String(localized: "External Displays"), selection: $rule.when.externalDisplays) {
                        Text(String(localized: "Any")).tag(String?.none)
                        Text(String(localized: "No external displays")).tag(String?.some("none"))
                        Text(String(localized: "External display connected")).tag(String?.some("connected"))
                    }
                }
                Section(String(localized: "Actions")) {
                    Picker(String(localized: "Mode"), selection: $rule.set.mode) {
                        Text(String(localized: "No change")).tag(String?.none)
                        ForEach(AwakeMode.allCases) { mode in
                            Text(mode.displayName).tag(String?.some(mode.rawValue))
                        }
                    }
                    choices(String(localized: "Keep Display On"), selection: $rule.set.keepDisplayAwake,
                            nilLabel: String(localized: "No change"), yes: String(localized: "Keep Display On"),
                            no: String(localized: "Allow Display Sleep"))
                    Picker(String(localized: "Clamshell Strategy"), selection: $rule.set.strategy) {
                        Text(String(localized: "No change")).tag(String?.none)
                        ForEach([ClamshellStrategy.virtualDisplayOnLock, .virtualDisplayAlways]) { strategy in
                            Text(strategy.displayName).tag(String?.some(strategy.rawValue))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(CaffeinateTheme.lockCrimson)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .top], 16)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 440, height: 550)
    }

    private func choices(_ title: String, selection: Binding<Bool?>, nilLabel: String, yes: String, no: String) -> some View {
        Picker(title, selection: selection) {
            Text(nilLabel).tag(Bool?.none)
            Text(yes).tag(Bool?.some(true))
            Text(no).tag(Bool?.some(false))
        }
    }

    private func save() {
        guard let value = Int(priority), (0...1000).contains(value) else {
            failure = String(localized: "Use a priority from 0 to 1000.")
            return
        }
        rule.priority = value
        do {
            try draft.commit(rule, to: appState)
            dismiss()
        } catch {
            failure = (error as? ConfigIssue)?.reason ?? error.localizedDescription
        }
    }
}
