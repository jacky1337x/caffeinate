import AppKit
import SwiftUI

struct ConfigurationView: View {
    let appState: AppState
    let session: ConfigurationSession
    @State private var preview: ConfigurationSession.RestorePreview?
    @State private var copySucceeded = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: (session.file.url.path as NSString).abbreviatingWithTildeInPath)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer()
                    if let revision = session.revision {
                        Text(verbatim: String(revision.prefix(10)))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .help(revision)
                            .textSelection(.enabled)
                    }
                }
                if let problem = session.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(CaffeinateTheme.warningOrange)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(session.document == nil
                         ? String(localized: "No valid configuration is available. Fix the file and reload.")
                         : String(localized: "Your last valid settings are still in use."))
                        .font(.caption)
                } else {
                    Label(String(localized: "Changes are applied automatically after validation."), systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                HStack {
                    Button(String(localized: "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([session.file.url])
                    }
                    Button(String(localized: "Reload")) { session.reload() }
                    Button(String(localized: "Restore Previous…")) { preview = session.previewRestore() }
                        .disabled(!session.canRestore)
                }
                Divider()
                Toggle(String(localized: "Allow local commands with caff"), isOn: Binding(
                    get: { session.preferences?.cli == true },
                    set: { appState.setCLIEnabled($0) }
                ))
                Text(String(localized: "Processes running as your macOS user can check status, set timers and lock this Mac. File editing stays available when commands are off."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(String(localized: "Enable MCP for external agents"), isOn: Binding(
                    get: { session.preferences?.mcp == true },
                    set: { appState.setMCPEnabled($0) }
                ))
                Text(String(localized: "Connect a trusted client to caff mcp to read or change power preferences. Status, timers and screen locking also require local commands."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem = appState.cliProblem {
                    Text(problem).foregroundStyle(CaffeinateTheme.warningOrange)
                }
                Button(copySucceeded ? String(localized: "Path Copied") : String(localized: "Copy caff Path")) {
                    guard let url = Bundle.main.url(forAuxiliaryExecutable: "caff") else { return }
                    NSPasteboard.general.clearContents()
                    copySucceeded = NSPasteboard.general.setString(url.path, forType: .string)
                }
                .controlSize(.small)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(String(localized: "Configuration & CLI"), systemImage: "terminal")
        }
        .alert(String(localized: "Restore the previous configuration?"), isPresented: Binding(
            get: { preview != nil }, set: { if !$0 { preview = nil } }
        ), presenting: preview) { candidate in
            Button(String(localized: "Restore")) { session.rollback(candidate) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { candidate in
            Text(candidate.summary)
        }
    }
}
