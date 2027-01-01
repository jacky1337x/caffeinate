import CaffeinateCore
import Charts
import SwiftUI

/// The Mac controls sampling and sharing. These views only use the current
/// authenticated session and never ask the relay for telemetry.
struct PerformanceSection: View {
    let store: RemoteStore

    var body: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let current = store.currentMonitoring, !store.monitoringHistory.isEmpty {
                    PerformanceGraphs(current: current, history: store.monitoringHistory)
                } else if store.snapshot?.monitoring != nil && store.currentMonitoring == nil {
                    Label(String(localized: "Monitoring data expired. Current status is unknown."),
                          systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                } else {
                    setup
                }
            }
        } header: {
            HStack {
                Text(String(localized: "Performance"))
                Spacer()
                if let time = store.lastSync {
                    Text(time, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                }
            }
        } footer: {
            if store.snapshot?.monitoring != nil && !store.monitoringHistory.isEmpty {
                Text(String(localized: "Memory is estimated. Rates combine active Wi-Fi and Ethernet links. A dash means no reading is available."))
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(String(localized: "View Mac performance"), systemImage: "chart.xyaxis.line")
                .font(.headline)
                .accessibilityIdentifier("performance.unavailable")
            Text(String(localized: "On your Mac, open Monitoring, click Options, then enable these settings."))
                .font(.subheadline).foregroundStyle(.secondary)
            Label(String(localized: "Sample performance on this Mac"), systemImage: "cpu")
            Label(String(localized: "Share a summary with paired devices"), systemImage: "iphone")
            Divider()
            Text(String(localized: "Shares performance, task counts, display interruptions and alerts. Task names, IDs and progress stay on this Mac."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PerformanceGraphs: View {
    let current: MonitoringSummary
    let history: [MonitoringSummary]
    @State private var selectedTime: Date?

    private enum Metric: Int {
        case cpu, memory, download, upload

        var label: String {
            switch self {
            case .cpu: String(localized: "CPU Usage")
            case .memory: String(localized: "Memory in Use")
            case .download: String(localized: "Download Rate")
            case .upload: String(localized: "Upload Rate")
            }
        }

        var icon: String {
            switch self {
            case .cpu: "cpu"
            case .memory: "memorychip"
            case .download: "arrow.down"
            case .upload: "arrow.up"
            }
        }

        var color: Color {
            switch self {
            case .cpu: .blue
            case .memory: .purple
            case .download: .teal
            case .upload: .orange
            }
        }

        func value(_ sample: MonitoringSummary) -> Double? {
            switch self {
            case .cpu:
                guard let cpu = sample.cpuPercent, (0...100).contains(cpu) else { return nil }
                return cpu
            case .memory:
                guard let used = sample.usedMemoryBytes, let total = sample.totalMemoryBytes,
                      total > 0, used <= total, Int64(exactly: total) != nil else { return nil }
                return 100 * Double(used) / Double(total)
            case .download, .upload:
                let speed = self == .download ? sample.receivedBytesPerSecond : sample.sentBytesPerSecond
                guard let speed, speed >= 0, Int64(exactly: speed.rounded()) != nil else { return nil }
                return speed
            }
        }

        func formatted(_ sample: MonitoringSummary) -> String {
            guard let value = value(sample) else { return "—" }
            switch self {
            case .cpu: return (value / 100).formatted(.percent.precision(.fractionLength(0...1)))
            case .memory:
                guard let used = sample.usedMemoryBytes.flatMap(Int64.init(exactly:)),
                      let total = sample.totalMemoryBytes.flatMap(Int64.init(exactly:)) else { return "—" }
                let style = ByteCountFormatStyle(style: .memory, spellsOutZero: false)
                return "\(used.formatted(style)) / \(total.formatted(style))"
            case .download, .upload: return Self.speed(value)
            }
        }

        static func speed(_ bytes: Double) -> String {
            guard let count = Int64(exactly: bytes.rounded()) else { return "—" }
            let amount = count.formatted(.byteCount(style: .file, spellsOutZero: false))
            return String(localized: "\(amount)/s")
        }
    }

    private var selected: MonitoringSummary? {
        guard let time = selectedTime, let first = history.first, time >= first.sampledAt else { return nil }
        return history.min { abs($0.sampledAt.timeIntervalSince(time)) < abs($1.sampledAt.timeIntervalSince(time)) }
    }

    var body: some View {
        let focus = selected
        let sample = focus ?? current
        VStack(alignment: .leading, spacing: 14) {
            if let focus {
                Label(focus.sampledAt.formatted(date: .omitted, time: .standard), systemImage: "clock")
                    .font(.footnote.monospacedDigit())
            } else {
                Text(String(localized: "Last 2 minutes · updated every 2 seconds"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            reading(.cpu, sample: sample)
                .accessibilityIdentifier("performance.cpu")
            graph([.cpu], focus: focus)
            Divider()
            reading(.memory, sample: sample)
                .accessibilityIdentifier("performance.memory")
            graph([.memory], focus: focus)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                reading(.download, sample: sample)
                reading(.upload, sample: sample)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("performance.network")
            graph([.download, .upload], focus: focus)
        }
        .padding(.vertical, 8)
    }

    private func reading(_ metric: Metric, sample: MonitoringSummary) -> some View {
        let title = Label {
            Text(metric.label)
        } icon: {
            Image(systemName: metric.icon).foregroundStyle(metric.color)
        }
        .font(.subheadline)
        let reading = Text(verbatim: metric.formatted(sample)).font(.headline.monospacedDigit())
        return ViewThatFits(in: .horizontal) {
            HStack { title; Spacer(minLength: 10); reading }
            VStack(alignment: .leading, spacing: 4) { title; reading }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: metric.label + ", " + metric.formatted(sample)))
    }

    private struct Point: Identifiable {
        let id: Int
        let metric: Metric
        let series: Int
        let time: Date
        let value: Double
    }

    private func points(for metrics: [Metric]) -> [Point] {
        var points: [Point] = []
        for metric in metrics {
            var segment = metric.rawValue
            for sample in history {
                guard let value = metric.value(sample) else {
                    segment += 4 // a missing reading breaks the line
                    continue
                }
                points.append(Point(id: points.count, metric: metric, series: segment,
                                    time: sample.sampledAt, value: value))
            }
        }
        return points
    }

    private func graph(_ metrics: [Metric], focus: MonitoringSummary?) -> some View {
        let points = points(for: metrics)
        let network = metrics.count > 1
        let top = network ? max(1, points.map(\.value).max() ?? 0) : 100
        let end = current.sampledAt
        let start = min(history.first?.sampledAt ?? end, end.addingTimeInterval(-15))
        return Chart {
            ForEach(points) { point in
                LineMark(x: .value("Time", point.time), y: .value(point.metric.label, point.value),
                         series: .value("Segment", point.series))
                    .foregroundStyle(point.metric.color)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round,
                                           dash: point.metric == .upload ? [4, 3] : []))
                if point.time == (focus?.sampledAt ?? end) {
                    PointMark(x: .value("Time", point.time), y: .value(point.metric.label, point.value))
                        .foregroundStyle(point.metric.color).symbolSize(30)
                }
            }
            if let focus {
                RuleMark(x: .value("Time", focus.sampledAt)).foregroundStyle(.secondary)
            }
        }
        .chartXScale(domain: start...end)
        .chartYScale(domain: 0...top)
        .chartXSelection(value: $selectedTime)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) {
                AxisValueLabel(format: .dateTime.hour().minute().second())
            }
        }
        .chartYAxis {
            AxisMarks(values: [0.0, top / 2, top]) { tick in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                if let value = tick.as(Double.self), value != top / 2 {
                    AxisValueLabel {
                        Text(verbatim: network ? Metric.speed(value) : (value / 100).formatted(.percent))
                            .monospacedDigit()
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: 105)
    }
}

struct MonitoringActivitySection: View {
    let store: RemoteStore

    var body: some View {
        if store.snapshot?.monitoring != nil {
            Section(String(localized: "Monitoring")) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let summary = store.currentMonitoring {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(alertLabels(summary.activeAlerts), id: \.self) { message in
                                Label(message, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(CaffeinateTheme.warningOrange)
                            }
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
                        .padding(.vertical, 6)
                    } else {
                        Text(String(localized: "Monitoring data expired. Current status is unknown."))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(verbatim: value).monospacedDigit() }
    }

    private var unknown: String { String(localized: "Unknown") }

    private func count(_ value: Int?) -> String {
        guard let value, value >= 0 else { return unknown }
        return value.formatted()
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
