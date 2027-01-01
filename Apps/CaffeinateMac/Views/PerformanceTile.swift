import SwiftUI

/// Both presentations use the same rolling series. Unknown samples break the
/// path instead of recording zero or joining across periods without data.
struct PerformanceTile: View {
    let appState: AppState
    let compact: Bool

    private enum Metric: CaseIterable {
        case cpu, memory, received, sent

        var label: String {
            switch self {
            case .cpu: String(localized: "CPU Usage")
            case .memory: String(localized: "Memory in Use")
            case .received: String(localized: "Download Rate")
            case .sent: String(localized: "Upload Rate")
            }
        }

        var icon: String {
            switch self {
            case .cpu: "cpu"
            case .memory: "memorychip"
            case .received: "arrow.down.circle"
            case .sent: "arrow.up.circle"
            }
        }

        var color: Color {
            switch self {
            case .cpu: CaffeinateTheme.shieldIndigo
            case .memory: .purple
            case .received: .teal
            case .sent: .orange
            }
        }

        func value(_ sample: PerformanceSample) -> Double? {
            switch self {
            case .cpu: return sample.cpuPercent
            case .memory:
                guard let used = sample.usedMemoryBytes, let total = sample.totalMemoryBytes, total > 0 else { return nil }
                return 100 * Double(used) / Double(total)
            case .received: return sample.receivedBytesPerSecond
            case .sent: return sample.sentBytesPerSecond
            }
        }

        func reading(_ sample: PerformanceSample?, compact: Bool) -> String {
            guard let sample, let value = value(sample) else { return "—" }
            switch self {
            case .cpu: return (value / 100).formatted(.percent.precision(.fractionLength(0...1)))
            case .memory:
                guard let used = sample.usedMemoryBytes.flatMap(Int64.init(exactly:)),
                      let total = sample.totalMemoryBytes.flatMap(Int64.init(exactly:)) else { return "—" }
                let style = ByteCountFormatStyle(style: .memory, spellsOutZero: false)
                if compact { return used.formatted(style) }
                return "\(used.formatted(style)) / \(total.formatted(style))"
            case .received, .sent:
                guard let bytes = Int64(exactly: value.rounded()) else { return "—" }
                let amount = bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
                return String(localized: "\(amount)/s")
            }
        }
    }

    var body: some View {
        if appState.performanceEnabled {
            let samples = appState.performance.history
            VStack(alignment: .leading, spacing: compact ? 7 : 12) {
                if compact {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                        ForEach(Metric.allCases, id: \.self) { metric in
                            GridRow {
                                Text(metric.label).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                graph(metric, samples).frame(width: 54, height: 16)
                                Text(verbatim: metric.reading(samples.last, compact: true))
                                    .fontWeight(.medium).monospacedDigit().fixedSize()
                                    .gridColumnAlignment(.trailing)
                            }
                        }
                    }
                } else {
                    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            chart(.cpu, samples)
                            chart(.memory, samples)
                        }
                        GridRow {
                            chart(.received, samples)
                            chart(.sent, samples)
                        }
                    }
                    HStack {
                        Text(String(localized: "Last 2 minutes · updated every 2 seconds"))
                        Spacer()
                        if let latest = samples.last {
                            Text(latest.timestamp, format: .dateTime.hour().minute().second()).monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(String(localized: "Memory is estimated. Rates combine active Wi-Fi and Ethernet links. A dash means no reading is available."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if compact {
            Text(String(localized: "Enable performance monitoring in Settings.")).foregroundStyle(.secondary)
        } else {
            ContentUnavailableView {
                Label(String(localized: "Performance monitoring is off"), systemImage: "gauge.with.needle")
            } description: {
                Text(String(localized: "Sample CPU, memory and network rates on this Mac. Samples stay in memory for up to two minutes."))
                    .frame(maxWidth: 350)
            } actions: {
                Button(String(localized: "Enable Performance Monitoring")) {
                    appState.setMonitoring(.performance, enabled: true)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(appState.configuration?.revision == nil || appState.configuration?.problem != nil)
            }
            .frame(maxWidth: .infinity, minHeight: 340)
        }
    }

    private func chart(_ metric: Metric, _ samples: [PerformanceSample]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(metric.label, systemImage: metric.icon)
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary, metric.color)
            Text(verbatim: metric.reading(samples.last, compact: false))
                .font(.title2.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
            graph(metric, samples).frame(height: 52)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)) }
        .accessibilityElement(children: .combine)
    }

    private func graph(_ metric: Metric, _ samples: [PerformanceSample]) -> some View {
        let values = samples.map { metric.value($0) }
        let maximum = metric == .memory || metric == .cpu ? 100.0 : max(1, values.compactMap { $0 }.max() ?? 0)
        let color = metric.color
        let small = compact
        return Canvas { context, size in
            if !small {
                for fraction in [0.0, 0.5, 1.0] {
                    var rule = Path()
                    rule.move(to: CGPoint(x: 0, y: size.height * fraction))
                    rule.addLine(to: CGPoint(x: size.width, y: size.height * fraction))
                    context.stroke(rule, with: .color(.secondary.opacity(0.18)), style: StrokeStyle(lineWidth: 0.7, dash: [3, 4]))
                }
            }
            guard let end = samples.last?.timestamp else { return }
            var line = Path()
            var previous: CGPoint?
            for (index, value) in values.enumerated() {
                guard let value else { previous = nil; continue }
                let age = end.timeIntervalSince(samples[index].timestamp)
                guard (0...120).contains(age) else { continue }
                let point = CGPoint(x: (size.width - 4) * (1 - age / 120) + 2,
                                    y: (size.height - 4) * (1 - value / maximum) + 2)
                if previous != nil { line.addLine(to: point) }
                else { line.move(to: point) }
                previous = point
                if index == values.count - 1 {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)),
                                 with: .color(color))
                }
            }
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: small ? 1.3 : 1.8,
                                                                           lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
