import SwiftUI
import CaffeinateCore

private extension WorkspaceLayout.Module {
    var title: String {
        switch self {
        case .timer: String(localized: "Quick Timer")
        case .telemetry: String(localized: "Mac Status")
        case .power: String(localized: "Power and Protection")
        case .devices: String(localized: "Paired Devices")
        case .diagnostics: String(localized: "Sleep Diagnostics")
        case .activity: String(localized: "Recent Events")
        case .automation: String(localized: "Automation")
        case .tools: String(localized: "Developer Tools")
        case .performance: String(localized: "Performance")
        case .tasks: String(localized: "External Tasks")
        }
    }

    var symbol: String {
        switch self {
        case .timer: "timer"
        case .telemetry: "laptopcomputer"
        case .power: "bolt.shield"
        case .devices: "iphone.radiowaves.left.and.right"
        case .diagnostics: "waveform.path.ecg"
        case .activity: "clock.arrow.circlepath"
        case .automation: "switch.2"
        case .tools: "terminal"
        case .performance: "gauge.with.needle"
        case .tasks: "checklist"
        }
    }
}

private extension WorkspaceLayout.Preset {
    var title: String {
        switch self {
        case .everyday: String(localized: "Everyday")
        case .monitoring: String(localized: "Monitoring")
        case .development: String(localized: "AI Development")
        }
    }
}

/// Only Save writes to the store. Editing a preset, dropping a tile, or
/// dismissing the panel changes at most the view's value-type draft.
struct WorkspaceEditorBar: View {
    let layouts: WorkspaceLayouts
    @Binding var draft: WorkspaceLayout?

    var body: some View {
        if let layout = draft {
            HStack(spacing: 8) {
                Menu {
                    ForEach(layout.hidden, id: \.self) { module in
                        Button { draft?.add(module) } label: {
                            Label(module.title, systemImage: module.symbol)
                        }
                    }
                } label: {
                    Label(String(localized: "Add Module"), systemImage: "plus")
                }
                .disabled(layout.hidden.isEmpty)
                .fixedSize()

                Menu(String(localized: "Presets")) {
                    ForEach(WorkspaceLayout.Preset.allCases, id: \.self) { preset in
                        Button(preset.title) { draft = WorkspaceLayout(layout.surface, preset: preset) }
                    }
                }
                .fixedSize()

                Spacer(minLength: 0)
                Button(String(localized: "Cancel")) { draft = nil }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    layouts.save(layout)
                    draft = nil
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .controlSize(layout.surface == .panel ? .small : .regular)
        }
    }
}

/// Both surfaces share the same read-only previews and editing actions.
/// The caller supplies surface-specific controls, such as the timer.
struct WorkspaceModulesView<Content: View>: View {
    let appState: AppState
    let saved: WorkspaceLayout
    @Binding var draft: WorkspaceLayout?
    var openDevices: (() -> Void)? = nil
    var spacious = false
    @ViewBuilder var content: (WorkspaceLayout.Module) -> Content
    @State private var narrow = true
    @State private var dropTarget: WorkspaceLayout.Module?

    private var layout: WorkspaceLayout { draft ?? saved }
    private var panel: Bool { saved.surface == .panel }
    private var compact: Bool { panel || narrow }

    var body: some View {
        VStack(alignment: .leading, spacing: panel ? 10 : 14) {
            if layout.items.isEmpty && draft != nil {
                Text(String(localized: "Add a module or choose a preset."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(Array(layout.rows(compact: compact).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 14) {
                    ForEach(row) { item in
                        tile(item)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    if !compact, row.count == 1, row.first?.fullWidth == false {
                        Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width < 620 } action: { narrow = $0 }
    }

    @ViewBuilder
    private func tile(_ item: WorkspaceLayout.Item) -> some View {
        let module = item.id
        if panel && draft == nil && (module == .timer || module == .telemetry) {
            content(module)
        } else {
            VStack(alignment: .leading, spacing: panel ? 7 : 12) {
                if let draft {
                    editorHeader(item, in: draft)
                } else {
                    Label(module.title, systemImage: module.symbol)
                        .font(panel ? .subheadline.weight(.semibold) : .headline)
                        .foregroundStyle(.primary, CaffeinateTheme.shieldIndigo)
                }
                Group {
                    switch module {
                    case .power, .timer, .telemetry: content(module)
                    default: facts(module)
                    }
                }
                .disabled(draft != nil)
            }
            .frame(maxWidth: .infinity, maxHeight: panel ? nil : .infinity, alignment: .topLeading)
            .padding(panel ? 10 : 14)
            .macGroupSurface()
            .overlay {
                if dropTarget == module {
                    RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .dropDestination(for: String.self) { values, _ in
                guard draft != nil, values.count == 1,
                      let source = layout.items.first(where: { token($0.id) == values[0] }) else { return false }
                draft?.move(source.id, to: module)
                return true
            } isTargeted: { targeted in
                if draft != nil && targeted {
                    dropTarget = module
                } else if dropTarget == module {
                    dropTarget = nil
                }
            }
        }
    }

    private func token(_ module: WorkspaceLayout.Module) -> String {
        "caffeinate-layout.\(saved.surface.rawValue).\(module.rawValue)"
    }

    private func editorHeader(_ item: WorkspaceLayout.Item, in layout: WorkspaceLayout) -> some View {
        let module = item.id
        let index = layout.items.firstIndex { $0.id == module } ?? 0
        return HStack(spacing: 6) {
            Label(module.title, systemImage: "line.3.horizontal")
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help(String(localized: "Drag to reorder"))
                .draggable(token(module))
            editorButton(String(localized: "Move Up"), "chevron.up") {
                if index > 0 { draft?.move(module, to: layout.items[index - 1].id) }
            }
            .disabled(index == 0)
            editorButton(String(localized: "Move Down"), "chevron.down") {
                if index + 1 < layout.items.count { draft?.move(module, to: layout.items[index + 1].id) }
            }
            .disabled(index + 1 >= layout.items.count)
            if !panel {
                editorButton(item.fullWidth ? String(localized: "Use Half Width") : String(localized: "Use Full Width"),
                             item.fullWidth ? "rectangle.split.2x1" : "arrow.left.and.right") {
                    draft?.resize(module)
                }
            }
            editorButton(String(localized: "Hide Module"), "minus.circle") { draft?.hide(module) }
        }
    }

    private func editorButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.borderless)
        .help(label)
    }

    @ViewBuilder private func facts(_ module: WorkspaceLayout.Module) -> some View {
        VStack(alignment: .leading, spacing: panel ? 5 : (spacious ? 12 : 8)) {
            switch module {
            case .performance:
                PerformanceTile(appState: appState, compact: true)
            case .tasks:
                TaskListView(appState: appState, compact: true)
            case .devices:
                metric(String(localized: "Local Network Service"), value: networkStatus)
                metric(String(localized: "Paired devices"), value: appState.pairedPeers.count.formatted())
                metric(String(localized: "Connected iOS devices"), value: appState.connectedPeers.count.formatted())
                if !panel, let openDevices {
                    Button(action: openDevices) {
                        HStack(spacing: 4) {
                            Text(String(localized: "Pair iOS Devices"))
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        }
                    }
                    .buttonStyle(.link).padding(.top, 5)
                }
                ForEach(appState.connectedPeers.prefix(3)) { peer in
                    Label(peer.name, systemImage: "iphone")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(peer.name)
                }
            case .diagnostics:
                metric(String(localized: "Disconnects"), value: appState.displayDropoutCount.formatted())
                metric(String(localized: "Sleep notices"), value: appState.diagnostics.systemSleepNotices.formatted())
                metric(String(localized: "Observation gaps"), value: appState.diagnostics.observationGaps.formatted())
            case .activity:
                if appState.activity.entries.isEmpty {
                    Text(String(localized: "No events yet")).foregroundStyle(.secondary)
                }
                ForEach(appState.activity.entries.prefix(panel ? 2 : 4)) { event in
                    HStack(spacing: 8) {
                        Image(systemName: event.source.icon)
                            .foregroundStyle(event.level == .warning ? CaffeinateTheme.warningOrange : .secondary)
                            .frame(width: 16)
                        Text(event.title).lineLimit(1).help(event.detail)
                        Spacer(minLength: 0)
                        Text(event.timestamp, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            case .automation:
                metric(String(localized: "Enabled Rules"), value: appState.automationRules.filter(\.enabled).count.formatted())
                metric(String(localized: "Matched Rules"), value: appState.matchedRuleIDs.count.formatted())
                ForEach(appState.matchedRuleIDs.prefix(3), id: \.self) { id in
                    Label(id, systemImage: appState.ruleSources.values.contains(id) ? "checkmark.circle.fill" : "arrow.down.circle")
                        .lineLimit(1).help(id)
                }
            case .tools:
                let prefs = appState.configuration?.preferences
                metric("caff", value: appState.cliProblem != nil ? String(localized: "Unavailable") : enabled(prefs?.cli))
                metric("MCP", value: appState.configuration?.problem != nil ? String(localized: "Unavailable") : enabled(prefs?.mcp))
                if let revision = appState.configuration?.revision {
                    metric(String(localized: "Revision"), value: String(revision.prefix(10)))
                }
            case .power, .timer, .telemetry:
                EmptyView()
            }
        }
        .font(panel ? .caption : (spacious ? .body : .subheadline))
    }

    private var networkStatus: String {
        if !appState.lanServerEnabled { return String(localized: "Disabled") }
        if appState.remoteStorageUnavailable { return String(localized: "Unavailable") }
        return appState.listeningPort == nil ? String(localized: "Starting") : String(localized: "Ready")
    }

    private func enabled(_ value: Bool?) -> String {
        guard let value else { return String(localized: "Unknown") }
        return value ? String(localized: "Enabled") : String(localized: "Disabled")
    }

    private func metric(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).fontWeight(.medium).monospacedDigit()
        }
    }
}
