import CaffeinateCore
import SwiftUI

/// Read-only aggregate data. Never cache this section in the offline report.
struct MonitoringSection: View {
    let store: RemoteStore
    @State private var expanded = false

    var body: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let summary = store.currentMonitoring {
                    DisclosureGroup(isExpanded: $expanded) {
                        details(summary)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            heading
                            ForEach(alertLabels(summary.activeAlerts), id: \.self) { message in
                                Label(message, systemImage: "exclamationmark.triangle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(CaffeinateTheme.warningOrange)
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        heading
                        Label(String(localized: "Monitoring data expired. Current status is unknown."),
                              systemImage: "clock.arrow.circlepath")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(String(localized: "Monitoring"), systemImage: "waveform.path.ecg")
                .font(.headline)
            if let received = store.lastSync {
                Text(String(localized: "Last sync · \(received.formatted(date: .abbreviated, time: .standard))"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func details(_ summary: MonitoringSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            metric(String(localized: "CPU Usage"), cpu(summary.cpuPercent))
            metric(String(localized: "Memory in Use"), memory(summary))
            metric(String(localized: "Download Rate"), rate(summary.receivedBytesPerSecond))
            metric(String(localized: "Upload Rate"), rate(summary.sentBytesPerSecond))
            Divider()
            metric(String(localized: "Display Interruptions"), count(summary.displayInterruptions))
            metric(String(localized: "Missing External Displays"), count(summary.disconnectedDisplays))
            Divider()
            if summary.runningTasks == nil && summary.waitingTasks == nil &&
                summary.failedTasks == nil && summary.staleTasks == nil {
                metric(String(localized: "External Tasks"), String(localized: "Disabled"))
            } else {
                metric(String(localized: "Running Tasks"), count(summary.runningTasks))
                metric(String(localized: "Waiting for Input"), count(summary.waitingTasks))
                metric(String(localized: "Failed Tasks"), count(summary.failedTasks))
                metric(String(localized: "Outdated Task Reports"), count(summary.staleTasks))
            }
        }
        .font(.subheadline)
        .padding(.top, 10)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(verbatim: value).monospacedDigit() }
    }

    private var unknown: String { String(localized: "Unknown") }

    private func count(_ value: Int?) -> String {
        guard let value, value >= 0 else { return unknown }
        return value.formatted()
    }

    private func cpu(_ percent: Double?) -> String {
        guard let percent, (0...100).contains(percent) else { return unknown }
        return (percent / 100).formatted(.percent.precision(.fractionLength(0...1)))
    }

    private func memory(_ summary: MonitoringSummary) -> String {
        guard let used = summary.usedMemoryBytes.flatMap(Int64.init(exactly:)),
              let total = summary.totalMemoryBytes.flatMap(Int64.init(exactly:)),
              total > 0, used <= total else { return unknown }
        let format = ByteCountFormatStyle(style: .memory, spellsOutZero: false)
        return "\(used.formatted(format)) / \(total.formatted(format))"
    }

    private func rate(_ value: Double?) -> String {
        guard let value, value >= 0, let bytes = Int64(exactly: value.rounded()) else { return unknown }
        let size = bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
        return String(localized: "\(size)/s")
    }

    /// Keep unknown codes visible without rendering strings from a remote host.
    private func alertLabels(_ codes: [String]) -> [String] {
        var labels = [String]()
        for code in codes {
            let text = switch code {
            case "displayLoss": String(localized: "External display disconnected")
            case "shieldFailure": String(localized: "Check clamshell protection on your Mac.")
            case "sleepRestore": String(localized: "System sleep change not confirmed")
            case "assertionFailure": String(localized: "Keep-awake request failed.")
            case "taskWaiting": String(localized: "A task needs input in the original tool.")
            case "taskFailed": String(localized: "An external task reported a failure.")
            case "taskStale": String(localized: "A task report is out of date.")
            case "observationGap": String(localized: "Monitoring was interrupted.")
            default: String(localized: "Check alerts on your Mac.")
            }
            if !labels.contains(text) { labels.append(text) }
        }
        return labels
    }
}
