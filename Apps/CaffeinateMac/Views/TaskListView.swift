import SwiftUI

/// Task names and identifiers come from a local tool. Display as literal text,
/// never as Markdown, links or commands to execute.
struct TaskListView: View {
    let appState: AppState
    let compact: Bool
    @State private var clearing = false
    @State private var filter: Filter = .all

    private enum Filter: CaseIterable { case all, active, attention, finished }

    private var visible: [AgentTaskRecord] {
        appState.tasks.records.filter { record in
            switch filter {
            case .all: true
            case .active: !record.stale && record.report.state == .running
            case .attention: record.stale || [.waiting, .failed].contains(record.report.state)
            case .finished: !record.report.state.isActive
            }
        }
    }

    var body: some View {
        if !appState.tasksEnabled {
            if compact {
                Text(String(localized: "Enable task reports in Settings.")).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView {
                    Label(String(localized: "Task reporting is off"), systemImage: "checklist")
                } description: {
                    Text(String(localized: "Show only tasks reported through caff. Processes running as your macOS user can send and read reports."))
                        .frame(maxWidth: 350)
                } actions: {
                    Button(String(localized: "Enable Task Reports")) {
                        appState.setMonitoring(.tasks, enabled: true)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(appState.configuration?.revision == nil || appState.configuration?.problem != nil)
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            }
        } else {
            VStack(alignment: .leading, spacing: compact ? 8 : 12) {
                if !compact {
                    if appState.configuration?.preferences?.cli != true || appState.cliProblem != nil {
                        Label(String(localized: "Local commands are unavailable. Check Settings before sending reports."),
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(CaffeinateTheme.warningOrange)
                    }
                    HStack {
                        Picker(String(localized: "Tasks"), selection: $filter) {
                            Text(String(localized: "All")).tag(Filter.all)
                            Text(String(localized: "Running")).tag(Filter.active)
                            Text(String(localized: "Needs Attention")).tag(Filter.attention)
                            Text(String(localized: "Finished")).tag(Filter.finished)
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                        Spacer()
                        Button(String(localized: "Clear Reports…")) { clearing = true }
                            .disabled(appState.tasks.records.isEmpty)
                    }
                }
                if visible.isEmpty {
                    Text(String(localized: "No task reports")).foregroundStyle(.secondary)
                }
                ForEach(visible.prefix(compact ? 3 : AgentTaskStore.capacity)) { record in
                    row(record)
                }
                if !compact {
                    Divider()
                    Text(String(localized: "A report expires when its tool stops updating it. Continue waiting tasks in the original tool."))
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup(String(localized: "How to report a task")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(localized: "Use the caff path from Settings. Send updates with the same source and ID."))
                            Text(verbatim: "caff tasks report build job-1 running --progress 40\ncaff tasks report build job-1 succeeded")
                                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .alert(String(localized: "Clear all task reports?"), isPresented: $clearing) {
                Button(String(localized: "Clear"), role: .destructive) { appState.clearTasks() }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "This removes local reports and their history. The original tasks keep running."))
            }
        }
    }

    private func tint(_ record: AgentTaskRecord) -> Color {
        if record.stale { return .secondary }
        switch record.report.state {
        case .running: return CaffeinateTheme.shieldIndigo
        case .waiting: return CaffeinateTheme.warningOrange
        case .failed: return CaffeinateTheme.lockCrimson
        case .succeeded: return CaffeinateTheme.secureGreen
        case .cancelled: return .secondary
        }
    }

    private func row(_ record: AgentTaskRecord) -> some View {
        let report = record.report
        let color = tint(record)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(verbatim: report.title ?? record.id)
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .help(report.title ?? record.id)
                Spacer(minLength: 4)
                Text(record.statusLabel).foregroundStyle(color).fixedSize()
                if !compact {
                    Button {
                        try? appState.removeTask(source: report.source, id: report.id)
                    } label: {
                        Label(String(localized: "Remove Report"), systemImage: "xmark.circle")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Remove Report"))
                }
            }
            if !compact {
                HStack {
                    if report.title != nil {
                        Text(verbatim: record.id).lineLimit(1).truncationMode(.middle)
                            .help(record.id).textSelection(.enabled)
                    }
                    Spacer()
                    Text(record.updatedAt, format: .dateTime.month().day().hour().minute().second())
                        .monospacedDigit().fixedSize()
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if let progress = report.progress, !record.stale {
                HStack(spacing: 10) {
                    ProgressView(value: Double(progress), total: 100).tint(color)
                    Text(verbatim: (Double(progress) / 100).formatted(.percent))
                        .monospacedDigit().font(.caption)
                }
            }
        }
        .padding(compact ? 0 : 12)
        .background(compact ? .clear : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}
