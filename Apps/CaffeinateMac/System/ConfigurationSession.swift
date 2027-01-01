import Darwin
import Foundation
import Observation

/// Owns the accepted revision. An invalid edit never becomes the source of a
/// subsequent GUI write or replaces the last known good in-memory policy.
@MainActor
@Observable
final class ConfigurationSession {
    let file: ConfigFile
    private(set) var document: ConfigDocument?
    private(set) var problem: String?
    private(set) var canRestore = false
    private(set) var diskRevision: String?
    var preferences: PowerPreferences? { document.map(PowerPreferences.init) }
    var revision: String? { document?.revision }

    @ObservationIgnored private var watchers: [any DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored var onReload: ((PowerPreferences?) -> Void)?

    init(file: ConfigFile) { self.file = file }

    func start(initial: @autoclosure () throws -> ConfigDocument) {
        running = true
        do {
            let doc = try file.createIfNeeded((try? file.readLastGood()) ?? initial())
            accept(doc)
            try file.installSchemaIfMissing()
        } catch {
            document = try? file.readLastGood()
            failed(error)
        }
        watch()
        // An editor could have replaced the file between migration and watch().
        if (try? file.currentRevision()) != diskRevision { scheduleReload() }
    }

    func stop() {
        running = false
        debounce?.cancel()
        debounce = nil
        watchers.forEach { $0.cancel() }
        watchers.removeAll()
        onReload = nil
    }

    @discardableResult
    func reload() -> Bool {
        guard running else { return false }
        watch()
        do {
            let next = try file.read()
            if next.data != document?.data || problem != nil {
                try file.accept(next)
                let previous = preferences
                accept(next)
                onReload?(previous)
            }
            return true
        } catch {
            failed(error)
            return false
        }
    }

    func save(_ changes: [String: String]) -> Bool {
        do {
            guard let revision else { throw ConfigFileError.conflict }
            let next = try file.update(changes, expectedRevision: revision)
            accept(next)
            return true
        } catch {
            failed(error)
            if error as? ConfigFileError == .conflict { scheduleReload() }
            return false
        }
    }

    func saveRules(_ rules: [AutomationRule], expectedRevision: String) throws {
        guard running, expectedRevision == revision else { throw ConfigFileError.conflict }
        try AutomationRule.validate(rules)
        do {
            let previous = preferences
            let next = try file.saveRules(rules, expectedRevision: expectedRevision)
            accept(next)
            onReload?(previous)
        } catch {
            scheduleReload()
            throw error
        }
    }

    func saveWorkDisplays(_ profiles: [WorkDisplayProfile], expectedRevision: String) throws {
        guard running, expectedRevision == revision else { throw ConfigFileError.conflict }
        do {
            let previous = preferences
            let next = try file.saveWorkDisplays(profiles, expectedRevision: expectedRevision)
            accept(next)
            onReload?(previous)
        } catch {
            scheduleReload()
            throw error
        }
    }

    struct RestorePreview {
        let revision: String
        let candidate: String
        let summary: String
    }

    func previewRestore() -> RestorePreview? {
        do {
            guard let diskRevision, try file.currentRevision() == diskRevision else { throw ConfigFileError.conflict }
            let target = try file.rollbackCandidate()
            let from = document?.values ?? [:]
            var changes = target.values.keys.sorted().compactMap { key -> String? in
                guard let value = target.values[key], from[key] != value else { return nil }
                return "\(key)   \(from[key] ?? "—") → \(value)"
            }
            let before = document?.rules ?? []
            for rule in before where !target.rules.contains(rule) {
                changes.append("− rules.\(rule.id)")
            }
            for rule in target.rules where !before.contains(rule) {
                changes.append("+ rules.\(rule.id)")
            }
            let displays = document?.workDisplays ?? []
            for profile in displays where !target.workDisplays.contains(profile) {
                changes.append("− workDisplays · \(profile.name)")
            }
            for profile in target.workDisplays where !displays.contains(profile) {
                changes.append("+ workDisplays · \(profile.name)")
            }
            let summary = changes.isEmpty
                ? String(localized: "Restore the last validated file without changing the active settings.")
                : changes.joined(separator: "\n")
            return RestorePreview(revision: diskRevision, candidate: target.revision, summary: summary)
        } catch {
            failed(error)
            return nil
        }
    }

    func rollback(_ preview: RestorePreview) {
        do {
            let next = try file.rollback(expectedRevision: preview.revision, expectedCandidate: preview.candidate)
            let previous = preferences
            accept(next)
            onReload?(previous)
        } catch { failed(error) }
    }

    private func accept(_ next: ConfigDocument) {
        document = next
        diskRevision = next.revision
        canRestore = (try? file.rollbackCandidate()) != nil
        problem = nil
    }

    private func failed(_ error: any Error) {
        diskRevision = try? file.currentRevision()
        canRestore = (try? file.rollbackCandidate()) != nil
        if let issue = error as? ConfigIssue {
            let line = String(issue.line)
            let column = String(issue.column)
            problem = String(localized: "Invalid configuration at \(issue.path) (line \(line), column \(column)).") + " " + issue.reason
        } else if let failure = error as? ConfigFileError {
            problem = failure.localizedDescription
        } else {
            problem = String(localized: "Couldn’t read or save the configuration. Check the file and its permissions.")
        }
    }

    // In-place edits change the file. Atomic replacement changes its parent.
    // Rebind before reading so subsequent saves target the new inode.
    private func watch() {
        watchers.forEach { $0.cancel() }
        watchers = [file.url.deletingLastPathComponent(), file.url].compactMap { url in
            let fd = open(url.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .delete, .rename, .attrib, .revoke], queue: .main
            )
            source.setEventHandler { [weak self] in self?.scheduleReload() }
            source.setCancelHandler { close(fd) }
            source.activate()
            return source
        }
    }

    private func scheduleReload() {
        guard running else { return }
        debounce?.cancel()
        debounce = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.reload()
        }
    }
}
