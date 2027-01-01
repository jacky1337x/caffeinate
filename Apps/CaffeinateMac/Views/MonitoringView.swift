import SwiftUI

struct MonitoringView: View {
    let appState: AppState
    enum Page { case performance, tasks, activity }
    @State private var page: Page
    @State private var options = false
    private var log: ActivityMonitor { appState.activity }

    init(appState: AppState, page: Page = .performance) {
        self.appState = appState
        _page = State(initialValue: page)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(String(localized: "Monitoring"), selection: $page) {
                Text(String(localized: "Performance")).tag(Page.performance)
                Text(String(localized: "External Tasks")).tag(Page.tasks)
                Text(String(localized: "Activity")).tag(Page.activity)
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(maxWidth: .infinity)
            if !log.alerts.isEmpty { alertList }
            switch page {
            case .performance: PerformanceTile(appState: appState, compact: false)
            case .tasks: TaskListView(appState: appState, compact: false)
            case .activity: ActivityTimeline(appState: appState)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { options.toggle() } label: {
                    Label(String(localized: "Options"), systemImage: "slider.horizontal.3")
                }
                .help(String(localized: "Options"))
                .popover(isPresented: $options, arrowEdge: .bottom) {
                    MonitoringOptions(appState: appState).padding(16).frame(width: 406)
                }
            }
        }
    }

    private var alertList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(log.alerts) { alert in
                HStack(spacing: 10) {
                    Label(alert.title, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary, alert.isPowerAlert ? CaffeinateTheme.lockCrimson : CaffeinateTheme.warningOrange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    switch alert {
                    case .displayLoss:
                        Button(String(localized: "Accept Arrangement")) { appState.acceptDisplayArrangement() }
                            .disabled(log.missingCount == nil)
                            .help(String(localized: "Use the current displays as a new baseline after an intentional disconnect."))
                    case .observationGap:
                        Button(String(localized: "Acknowledge")) { appState.acknowledgeMonitoringGap() }
                    case .taskFailed, .taskWaiting, .taskStale:
                        if page != .tasks {
                            Button(String(localized: "View Tasks")) { page = .tasks }
                        }
                    default:
                        EmptyView()
                    }
                }
                if alert == .displayLoss, let since = log.lossStartedAt {
                    let time = since.formatted(date: .abbreviated, time: .standard)
                    Text(String(localized: "First observed \(time). Accept only if the change was intentional."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .controlSize(.small).padding(14)
        .background(CaffeinateTheme.warningOrange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct MonitoringOptions: View {
    let appState: AppState
    @State private var confirmDisable = false

    var body: some View {
        GroupBox(String(localized: "Monitoring")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(String(localized: "Sample performance on this Mac"), isOn: Binding(
                    get: { appState.performanceEnabled },
                    set: { appState.setMonitoring(.performance, enabled: $0) }
                ))
                .disabled(appState.configuration?.revision == nil || appState.configuration?.problem != nil)
                Toggle(String(localized: "Accept task reports from local tools"), isOn: Binding(
                    get: { appState.tasksEnabled },
                    set: { value in
                        if !value && !appState.tasks.records.isEmpty { confirmDisable = true }
                        else { appState.setMonitoring(.tasks, enabled: value) }
                    }
                ))
                .disabled(appState.configuration?.revision == nil || appState.configuration?.problem != nil)
                note(String(localized: "With local commands enabled, processes running as your macOS user can read and update task reports."))
                Divider()
                Toggle(String(localized: "Share a summary with paired devices"), isOn: Binding(
                    get: { appState.shareMonitoring },
                    set: { appState.setMonitoringSharing($0) }
                ))
                note(String(localized: "Shares performance, task counts, display interruptions and alerts. Task names, IDs and progress stay on this Mac."))
                Toggle(String(localized: "Send macOS notifications for new alerts"), isOn: Binding(
                    get: { appState.notifications.enabled },
                    set: { enabled in Task { await appState.notifications.setEnabled(enabled) } }
                ))
                .disabled(appState.notifications.requesting)
                if let problem = appState.notifications.problem {
                    Text(problem).font(.caption).foregroundStyle(CaffeinateTheme.warningOrange)
                }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(String(localized: "Stop accepting task reports?"), isPresented: $confirmDisable) {
            Button(String(localized: "Disable and Clear"), role: .destructive) {
                appState.setMonitoring(.tasks, enabled: false)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This removes local reports and their history. The original tasks keep running."))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct ActivityTimeline: View {
    let appState: AppState
    @State private var source: ActivityEntry.Source?
    @State private var warningsOnly = false
    private var log: ActivityMonitor { appState.activity }
    private var entries: [ActivityEntry] {
        log.entries.filter {
            (source == nil || $0.source == source) && (!warningsOnly || $0.level == .warning)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox {
                HStack(alignment: .top, spacing: 12) {
                    metric(String(localized: "Disconnects"), appState.displayDropoutCount)
                    metric(String(localized: "Display Interruptions"), log.interruptions)
                    metric(String(localized: "Missing External Displays"), log.missingCount)
                    metric(String(localized: "Observation gaps"), appState.diagnostics.observationGaps)
                }
                .padding(8)
            }
            Text(String(localized: "Overlapping display losses count as one interruption. A disconnect or a monitoring gap alone cannot confirm sleep."))
                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker(String(localized: "Source"), selection: $source) {
                    Text(String(localized: "All Sources")).tag(ActivityEntry.Source?.none)
                    ForEach(ActivityEntry.Source.allCases) { item in
                        Text(item.label).tag(Optional(item))
                    }
                }.labelsHidden().fixedSize()
                Toggle(String(localized: "Alerts Only"), isOn: $warningsOnly)
                Spacer(minLength: 0)
                Text(String(localized: "This session")).foregroundStyle(.secondary).font(.caption)
            }
            if entries.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No events yet"), systemImage: "clock")
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(entry.timestamp, format: .dateTime.hour().minute().second()).monospacedDigit()
                            Text(entry.timestamp, format: .dateTime.month().day()).font(.caption2)
                        }
                        .font(.caption).foregroundStyle(.secondary).fixedSize()
                        Image(systemName: entry.source.icon)
                            .foregroundStyle(tint(for: entry.level))
                            .frame(width: 26, height: 26)
                            .background(tint(for: entry.level).opacity(0.12), in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                            if !entry.detail.isEmpty {
                                Text(verbatim: entry.detail).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(entry.source.label).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.vertical, 10)
                    Divider()
                }
            }
        }
    }

    private func tint(for level: ActivityEntry.Level) -> Color {
        switch level {
        case .info: CaffeinateTheme.shieldIndigo
        case .warning: CaffeinateTheme.warningOrange
        case .recovery: CaffeinateTheme.secureGreen
        }
    }

    private func metric(_ label: String, _ count: Int?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(count?.formatted() ?? "—").font(.title2.weight(.medium).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
