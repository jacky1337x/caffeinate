import SwiftUI
import UniformTypeIdentifiers

/// Preview, sharing and saving all refer to the same immutable bytes. A retry in
/// the background must not add events to an export the user already reviewed.
private struct DiagnosticFile: FileDocument, Transferable {
    static var readableContentTypes: [UTType] { [.json] }
    let bytes: Data
    let name = "Caffeinate-Diagnostics-" + Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")

    init(bytes: Data) { self.bytes = bytes }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { (file: DiagnosticFile) in file.bytes }
            .suggestedFileName { file in file.name + ".json" }
    }
}

struct PhoneDiagnosticsView: View {
    let log: PhoneDiagnostics
    @Environment(\.dismiss) private var dismiss
    @State private var file: DiagnosticFile?
    @State private var events: [PhoneDiagnostics.Entry] = []
    @State private var omitted = 0
    @State private var saving = false
    @State private var confirmingClear = false
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            List {
                if log.storageFailed {
                    Label(String(localized: "Couldn’t save logs on this device. You can still export the events shown here."),
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.primary, .orange)
                }
                if let file, !events.isEmpty {
                    Section {
                        ShareLink(item: file, preview: SharePreview(file.name + ".json", image: Image(systemName: "doc.text"))) {
                            Label(String(localized: "Share Log"), systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("diagnostics.share")
                        Button { saving = true } label: {
                            Label(String(localized: "Save to Files"), systemImage: "folder")
                        }
                        .accessibilityIdentifier("diagnostics.save")
                        NavigationLink {
                            ScrollView {
                                Text(verbatim: String(decoding: file.bytes, as: UTF8.self))
                                    .font(.footnote.monospaced()).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding()
                            }
                            .navigationTitle(String(localized: "Preview JSON"))
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            Label(String(localized: "Preview JSON"), systemImage: "doc.text")
                        }
                        .accessibilityIdentifier("diagnostics.preview")
                    } footer: {
                        Text(String(localized: "Includes app and OS versions, event times, connection routes and error categories. Excludes names, addresses, pairing codes, keys and message content."))
                    }
                }
                Section {
                    if events.isEmpty {
                        Text(String(localized: "No logs yet")).foregroundStyle(.secondary)
                    }
                    ForEach(events.reversed()) { entry in row(entry) }
                    if omitted > 0 {
                        LabeledContent(String(localized: "Earlier events omitted"), value: omitted.formatted())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(String(localized: "Recent Events"))
                } footer: {
                    Text(String(localized: "The last 250 events from the past 7 days are kept on this device. Nothing is sent automatically."))
                }
            }
            .navigationTitle(String(localized: "Diagnostic Logs"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                        .accessibilityIdentifier("diagnostics.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) { confirmingClear = true } label: {
                        Label(String(localized: "Clear Logs"), systemImage: "trash")
                    }
                    .disabled(events.isEmpty && !log.storageFailed)
                    .accessibilityIdentifier("diagnostics.clear")
                }
            }
            .onAppear { if file == nil { reload() } }
            .refreshable { reload() }
            .alert(String(localized: "Clear diagnostic logs?"), isPresented: $confirmingClear) {
                Button(String(localized: "Clear Logs"), role: .destructive) {
                    if !log.clear() {
                        notice = String(localized: "Couldn’t clear logs on this iPhone. Try again.")
                    }
                    reload()
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "This removes logs on this iPhone. Copies you already shared or saved are unaffected."))
            }
            .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button(String(localized: "OK"), role: .cancel) {}
            }
            .fileExporter(isPresented: $saving, document: file, contentType: .json, defaultFilename: file?.name) { result in
                switch result {
                case .success: notice = String(localized: "Log saved")
                case .failure(let error) where (error as? CocoaError)?.code == .userCancelled: break
                case .failure: notice = String(localized: "Couldn’t save the file. Choose another location and try again.")
                }
            }
        }
    }

    private func reload() {
        do { file = try DiagnosticFile(bytes: log.report()) }
        catch {
            file = nil
            notice = String(localized: "Couldn’t prepare the diagnostic file. Try again.")
        }
        events = log.entries
        omitted = log.omittedCount
    }

    private func row(_ entry: PhoneDiagnostics.Entry) -> some View {
        var details = [entry.outcome.displayName]
        if let route = entry.route { details.append(route.label) }
        if let reason = entry.reason { details.append(reason.displayName) }
        if let value = entry.value {
            switch entry.event {
            case .discovery: details.append(String(localized: "Nearby Macs") + " " + value.formatted())
            case .connection where entry.outcome == .succeeded:
                details.append(Duration.milliseconds(value).formatted(.units(allowed: [.milliseconds])))
            case .retry: details.append(Duration.seconds(value).formatted(.units(allowed: [.seconds])))
            default: break
            }
        }
        let warning = entry.outcome == .failed || entry.outcome == .unknown || entry.outcome == .unavailable
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                }
                Text(entry.event.displayName).font(.subheadline.weight(.medium))
                Spacer()
                Text(entry.date, format: .dateTime.month(.twoDigits).day().hour().minute().second())
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(details.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics.event." + entry.event.rawValue + "." + entry.outcome.rawValue)
    }
}
