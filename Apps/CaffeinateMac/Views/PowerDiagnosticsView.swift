import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Compact local history. System notifications are separate from display
/// enumeration and are deliberately never sent in the LAN event stream.
struct PowerDiagnosticsView: View {
    let appState: AppState
    @State private var saving = false
    @State private var exportError: String?

    private var history: PowerDiagnostics { appState.diagnostics }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Label(appState.virtualDisplayStatus, systemImage: "rectangle.dashed")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(appState.isVirtualDisplayActive ? CaffeinateTheme.secureGreen : .secondary)
                    Spacer()
                    Button {
                        saveReport()
                    } label: {
                        Label(String(localized: "Save Report…"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(saving || history.entries.isEmpty)
                }
                HStack(alignment: .top, spacing: 16) {
                    metric(String(localized: "External Displays"),
                           value: appState.telemetry.externalDisplays?.count.formatted() ?? "—")
                    metric(String(localized: "Disconnects"), value: appState.displayDropoutCount.formatted())
                    metric(String(localized: "Sleep notices"),
                           value: history.systemSleepNotices.formatted())
                    metric(String(localized: "Observation gaps"),
                           value: history.observationGaps.formatted())
                }

                let signals = history.entries.reversed().filter { $0.signal != .sample || $0.observationGapMilliseconds != nil }
                if !signals.isEmpty {
                    Divider()
                    ForEach(signals.prefix(4)) { entry in
                        HStack(alignment: .firstTextBaseline) {
                            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            if entry.signal != .sample { Text(signalLabel(entry.signal)) }
                            Spacer()
                            if let gap = entry.observationGapMilliseconds {
                                let seconds = (Double(gap) / 1000).formatted(.number.precision(.fractionLength(1)))
                                Text(String(localized: "Gap of \(seconds) s"))
                                    .foregroundStyle(CaffeinateTheme.warningOrange)
                            }
                        }
                        .font(.caption)
                    }
                }
                Text(String(localized: "Gaps of 5 seconds or more are recorded separately from sleep notifications. A gap alone cannot confirm sleep."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if (history.entries.first?.id ?? 0) > 1 {
                    Text(String(localized: "The report includes the latest \(String(PowerDiagnostics.capacity)) records."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let exportError {
                    Text(exportError)
                        .font(.caption)
                        .foregroundStyle(CaffeinateTheme.lockCrimson)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(String(localized: "Sleep Diagnostics"), systemImage: "waveform.path.ecg")
        }
    }

    private func metric(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title3.weight(.medium).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func signalLabel(_ signal: PowerDiagnostics.Signal) -> String {
        switch signal {
        case .sample: ""
        case .systemWillSleep: String(localized: "Mac preparing to sleep")
        case .systemDidWake: String(localized: "Mac woke up")
        case .screensDidSleep: String(localized: "Displays went to sleep")
        case .screensDidWake: String(localized: "Displays woke up")
        }
    }

    private func saveReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Caffeinate-Diagnostics.json"
        panel.message = String(localized: "The report includes your Mac model, macOS version, timestamps, and power and display states. Device names, addresses, and pairing data are excluded.")
        saving = true
        exportError = nil
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                saving = false
                return
            }
            let report = history.report(model: appState.modelIdentifier, osVersion: appState.osVersion)
            Task {
                defer { saving = false }
                do {
                    try await Task.detached(priority: .utility) {
                        try report.json().write(to: url, options: .atomic)
                    }.value
                } catch {
                    exportError = String(localized: "Couldn’t save the report. \(error.localizedDescription)")
                }
            }
        }
    }
}
