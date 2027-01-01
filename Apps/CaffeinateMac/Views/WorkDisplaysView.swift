import CaffeinateCore
import SwiftUI

private extension WorkDisplayProfile.Placement {
    var label: String {
        switch self {
        case .automatic: String(localized: "Extend Automatically")
        case .left: String(localized: "Extend Left")
        case .right: String(localized: "Extend Right")
        case .above: String(localized: "Extend Above")
        case .below: String(localized: "Extend Below")
        case .mirrorMain: String(localized: "Mirror Main Display")
        }
    }
}

private struct DisplayMeasurements: View {
    let dimensions: String
    let details: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: dimensions + " · " + details).fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: dimensions)
                Text(verbatim: details)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension WorkDisplayProfile {
    var target: DisplayMeasurements {
        let pixels = "\(outputWidth) × \(outputHeight)"
        let points = "\(logicalWidth) × \(logicalHeight)"
        return DisplayMeasurements(dimensions: String(localized: "\(pixels) pixels · \(points) points"),
                                   details: "\(refreshRate) Hz" + (hiDPI ? " · HiDPI" : "") + " · \(rotation)°")
    }
}

private enum WorkPreset: CaseIterable {
    case remote, portrait, presentation

    var label: String {
        switch self {
        case .remote: String(localized: "Remote Desktop")
        case .portrait: String(localized: "Portrait Reading")
        case .presentation: String(localized: "Presentation")
        }
    }

    var icon: String {
        switch self {
        case .remote: "desktopcomputer"
        case .portrait: "rectangle.portrait"
        case .presentation: "play.rectangle"
        }
    }

    func profile(excluding profiles: [WorkDisplayProfile]) -> WorkDisplayProfile {
        var serial: UInt32 = 2
        while profiles.contains(where: { $0.serial == serial }) { serial += 1 }
        let name = profiles.contains(where: { $0.name == label }) ? "\(label) \(serial)" : label
        return WorkDisplayProfile(id: UUID(), serial: serial, name: name,
                                  width: self == .remote ? 3840 : 1920,
                                  height: self == .remote ? 2160 : 1080, refreshRate: 60,
                                  hiDPI: self == .remote, rotation: self == .portrait ? 90 : 0,
                                  placement: self == .presentation ? .mirrorMain : .automatic)
    }
}

private struct WorkDraft: Identifiable {
    let profile: WorkDisplayProfile
    let revision: String
    var id: UUID { profile.id }
}

struct WorkDisplaysView: View {
    let appState: AppState
    let openShield: () -> Void
    @State private var draft: WorkDraft?
    @State private var deletion: WorkDraft?
    @State private var removal: Removal?
    @State private var error: String?
    @State private var protecting = false
    @State private var protectTask: Task<Void, Never>?

    private struct Removal {
        let ids: Set<UUID>
        let revision: UUID
    }

    private var manager: WorkDisplayManager { appState.workDisplays }
    private var editable: Bool {
        appState.configuration?.revision != nil && appState.configuration?.problem == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DisplayOverview(appState: appState, openDisplays: nil)
            GroupBox {
                HStack(spacing: 12) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.title2).foregroundStyle(CaffeinateTheme.shieldIndigo)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Keep-alive Display")).font(.headline)
                        Text(appState.virtualDisplayStatus).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(String(localized: "Clamshell Protection"), action: openShield)
                }
                .padding(8)
            }
            HStack {
                Text(String(localized: "Work Displays")).font(.title2.weight(.semibold))
                Spacer()
                if !manager.mountedIDs.isEmpty {
                    Button(String(localized: "Unmount All")) { remove(manager.mountedIDs) }
                }
                Menu {
                    presets
                } label: {
                    Label(String(localized: "New Display"), systemImage: "plus")
                } primaryAction: {
                    create(.remote)
                }
                .fixedSize()
                .disabled(!editable || manager.saved.count >= WorkDisplayProfile.capacity)
            }
            Text(String(localized: "Profiles are saved separately from active connections. Mount a display when you need it."))
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !manager.mountedIDs.isEmpty && appState.clamshellStrategy == .virtualDisplayOnLock {
                Label(String(localized: "Unlocking with the On Lock strategy also unmounts work displays."), systemImage: "lock.open")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !appState.workDisplaysAllowed {
                MacNoticeLabel(String(localized: "Mounting is paused. Check power and sleep protection."), symbol: "pause.circle")
            }
            if protecting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Checking the keep-alive display…"))
                    Spacer()
                    Button(String(localized: "Cancel")) { protectTask?.cancel() }
                }
            }
            if manager.profiles.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(String(localized: "Start with a preset")).font(.headline)
                        presets
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!editable)
            } else {
                ForEach(manager.profiles) { profile in card(profile) }
            }
        }
        .sheet(item: $draft) { WorkDisplayEditor(appState: appState, draft: $0) }
        .onDisappear { protectTask?.cancel() }
        .alert(String(localized: "Delete “\(deletion?.profile.name ?? "")”?"),
               isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { item in
            Button(String(localized: "Delete"), role: .destructive) {
                do {
                    guard !manager.mountedIDs.contains(item.id) else { throw WorkDisplayError.unavailable }
                    try appState.saveWorkDisplays(manager.saved.filter { $0.id != item.id }, revision: item.revision)
                } catch { self.error = error.localizedDescription }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(String(localized: "This removes the saved profile from this Mac."))
        }
        .alert(String(localized: "Remove the last display?"),
               isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { request in
            if appState.canSwitchToAlwaysOn {
                Button(String(localized: "Switch to Always On, Then Unmount")) {
                    protecting = true
                    protectTask = Task {
                        defer { protecting = false }
                        do { try await appState.protectAndRemoveWorkDisplays(request.ids, revision: request.revision) }
                        catch is CancellationError {}
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
            Button(String(localized: "Unmount Anyway"), role: .destructive) {
                do { try appState.removeWorkDisplays(request.ids, revision: request.revision, confirmed: true) }
                catch { self.error = error.localizedDescription }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(appState.canSwitchToAlwaysOn
                 ? String(localized: "Your Mac may sleep and disconnect. Switching to Always On saves that shield strategy and checks the keep-alive display before removal.")
                 : String(localized: "Your Mac may sleep and disconnect. Connect another display or open the lid first."))
        }
        .alert(String(localized: "Work Displays"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    @ViewBuilder private var presets: some View {
        ForEach(WorkPreset.allCases, id: \.self) { preset in
            Button { create(preset) } label: { Label(preset.label, systemImage: preset.icon) }
        }
    }

    private func create(_ preset: WorkPreset) {
        guard let revision = appState.configuration?.revision else { return }
        draft = WorkDraft(profile: preset.profile(excluding: manager.saved + manager.profiles), revision: revision)
    }

    private func remove(_ ids: Set<UUID>) {
        let revision = manager.revision
        do { try appState.removeWorkDisplays(ids, revision: revision) }
        catch WorkDisplayError.lastDisplay { removal = Removal(ids: ids, revision: revision) }
        catch { self.error = error.localizedDescription }
    }

    private func card(_ profile: WorkDisplayProfile) -> some View {
        let id = profile.id
        let state = manager.state(of: id)
        let saved = manager.saved.first(where: { $0.id == id })
        let mounted = manager.mountedIDs.contains(id)
        let revision = manager.revision
        return GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    DisplayGlyph(profile: profile, online: state == .online)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: profile.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            .help(profile.name)
                        HStack(spacing: 6) {
                            switch state {
                            case .saved:
                                Text(String(localized: "Saved")).foregroundStyle(.secondary)
                            case .connecting:
                                ProgressView().controlSize(.mini)
                                Text(String(localized: "Mounting…"))
                            case .online:
                                Label(String(localized: "Online"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(CaffeinateTheme.secureGreen)
                            case .failed:
                                MacNoticeLabel(String(localized: "Mount failed"))
                            }
                            Text(manager.placement(profile).label).foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    Spacer(minLength: 0)
                    if mounted {
                        Button(String(localized: "Unmount")) { remove([id]) }
                    } else {
                        Button(state == .failed ? String(localized: "Retry") : String(localized: "Mount")) {
                            do { try appState.changeWorkDisplay(id: id, mounted: true, revision: revision) }
                            catch { self.error = error.localizedDescription }
                        }
                        .disabled(!appState.workDisplaysAllowed || !manager.canMount(id) || !editable)
                        .buttonStyle(.borderedProminent)
                    }
                    if let saved, let configRevision = appState.configuration?.revision {
                        let edit = WorkDraft(profile: saved, revision: configRevision)
                        Menu {
                            if state == .online {
                                Menu(String(localized: "Arrange for This Session")) {
                                    ForEach(WorkDisplayProfile.Placement.allCases, id: \.self) { position in
                                        Button(position.label) {
                                            do { try appState.arrangeWorkDisplay(id, placement: position, revision: revision) }
                                            catch { self.error = error.localizedDescription }
                                        }
                                    }
                                }
                                Divider()
                            }
                            Button(String(localized: "Edit")) { draft = edit }
                            Button(String(localized: "Delete"), role: .destructive) { deletion = edit }
                                .disabled(mounted)
                        } label: {
                            Label(String(localized: "Edit"), systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly)
                        }
                        .menuStyle(.borderlessButton).fixedSize().disabled(!editable)
                    }
                }
                .disabled(protecting)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    GridRow {
                        Text(String(localized: "Target")).foregroundStyle(.secondary)
                        profile.target
                    }
                    if state == .online {
                        GridRow {
                            Text(String(localized: "Actual")).foregroundStyle(.secondary)
                            if let observed = manager.observed(id) { readback(observed) }
                            else { Text(String(localized: "Unknown")) }
                        }
                    }
                }
                .font(.subheadline.monospacedDigit())
                if let reason = manager.failures[id] {
                    warning(reason)
                } else if state == .online && !manager.placementAccepted(id) {
                    warning(String(localized: "macOS did not accept this arrangement. Review Displays in System Settings."))
                }
                if profile != saved {
                    warning(saved == nil ? String(localized: "Profile removed. This display stays connected until unmounted.")
                            : String(localized: "The saved changes will apply on the next mount."))
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func warning(_ reason: String) -> some View {
        MacNoticeLabel(reason).font(.caption)
    }

    private func readback(_ observed: WorkDisplayObservation) -> DisplayMeasurements {
        let pixels = "\(observed.pixelWidth) × \(observed.pixelHeight)"
        let points = "\(observed.logicalWidth) × \(observed.logicalHeight)"
        let rate = observed.refreshRate > 0
            ? observed.refreshRate.formatted(.number.precision(.fractionLength(0...2))) + " Hz" : "— Hz"
        var text = "\(rate) · \(observed.rotation)°"
        if let source = observed.mirrorSource {
            let name = appState.telemetry.displays.first(where: { $0.id == source }).map(appState.screenName) ?? "#\(source)"
            text += " · " + String(localized: "Mirroring \(name)")
        } else {
            text += " · " + String(localized: "Extended")
        }
        return DisplayMeasurements(dimensions: String(localized: "\(pixels) pixels · \(points) points"), details: text)
    }
}

private struct DisplayGlyph: View {
    let profile: WorkDisplayProfile
    let online: Bool

    var body: some View {
        let scale = 44.0 / max(1, Double(max(profile.outputWidth, profile.outputHeight)))
        let tint = online ? Color.teal : Color.secondary
        RoundedRectangle(cornerRadius: 4)
            .fill(tint.opacity(0.12))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint, lineWidth: 1.5))
            .frame(width: max(8, Double(profile.outputWidth) * scale),
                   height: max(8, Double(profile.outputHeight) * scale))
            .frame(width: 48, height: 46)
            .accessibilityHidden(true)
    }
}

private struct WorkDisplayEditor: View {
    let appState: AppState
    let draft: WorkDraft
    @State private var profile: WorkDisplayProfile
    @State private var width: String
    @State private var height: String
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState, draft: WorkDraft) {
        self.appState = appState
        self.draft = draft
        _profile = State(initialValue: draft.profile)
        _width = State(initialValue: String(draft.profile.width))
        _height = State(initialValue: String(draft.profile.height))
    }

    private var candidate: WorkDisplayProfile? {
        guard let w = Int(width), let h = Int(height), (480...8192).contains(w), (480...8192).contains(h) else { return nil }
        var next = profile
        next.width = w
        next.height = h
        return next
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                DisplayGlyph(profile: candidate ?? profile, online: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.workDisplays.saved.contains(where: { $0.id == profile.id })
                         ? String(localized: "Edit Display") : String(localized: "New Display"))
                        .font(.title2.weight(.semibold))
                    Group {
                        if let candidate { candidate.target }
                        else { Text(String(localized: "Use 480–8192 pixels per side.")) }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $profile.name)
                    LabeledContent(String(localized: "Output Pixels")) {
                        TextField(String(localized: "Width"), text: $width).labelsHidden().frame(width: 78)
                        Text(verbatim: "×").foregroundStyle(.secondary)
                        TextField(String(localized: "Height"), text: $height).labelsHidden().frame(width: 78)
                    }
                    Toggle(String(localized: "HiDPI (2×)"), isOn: $profile.hiDPI)
                    Picker(String(localized: "Refresh Rate"), selection: $profile.refreshRate) {
                        ForEach(WorkDisplayProfile.rates, id: \.self) { rate in
                            Text(verbatim: "\(rate) Hz").tag(rate)
                        }
                    }
                    Picker(String(localized: "Rotation"), selection: $profile.rotation) {
                        ForEach(WorkDisplayProfile.rotations, id: \.self) { degrees in
                            Text(verbatim: "\(degrees)°").tag(degrees)
                        }
                    }
                }
                Section {
                    Picker(String(localized: "Arrangement"), selection: $profile.placement) {
                        ForEach(WorkDisplayProfile.Placement.allCases, id: \.self) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    if profile.placement == .mirrorMain {
                        let name = appState.telemetry.displays.first(where: \.isMain).map(appState.screenName)
                        Text(String(localized: "Current main display: \(name ?? String(localized: "Unknown"))"))
                            .font(.caption)
                    }
                    Text(String(localized: "Changes apply on the next mount. macOS may adjust the mode and arrangement."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            Divider()
            if let error {
                MacNoticeLabel(error, tint: CaffeinateTheme.lockCrimson)
                    .fixedSize(horizontal: false, vertical: true).padding([.horizontal, .top], 14)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 470, height: 500)
    }

    private func save() {
        guard let candidate else {
            error = String(localized: "Use 480–8192 pixels per side.")
            return
        }
        do {
            var next = appState.workDisplays.saved
            if let index = next.firstIndex(where: { $0.id == draft.id }) { next[index] = candidate }
            else { next.append(candidate) }
            try appState.saveWorkDisplays(next, revision: draft.revision)
            dismiss()
        } catch {
            self.error = (error as? ConfigIssue)?.reason ?? error.localizedDescription
        }
    }
}
