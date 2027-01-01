import Foundation
import Observation

/// A small local journal for the phone. Neither the on-disk nor the exported
/// entry type can hold a peer, address, pairing code, error string or snapshot.
@MainActor
@Observable
final class PhoneDiagnostics {
    static let capacity = 250
    static let retentionDays = 7

    enum Event: String, Codable, CaseIterable {
        case launch, foreground, background, discovery, network, camera, pairing
        case connection, handshake, sync, retry, disconnect, unpair, routes, refresh
        case awake, lock, display, battery, notifications, subscription
    }

    enum Outcome: String, Codable, CaseIterable {
        case started, succeeded, failed, cancelled, pending, unknown, changed, unavailable
    }

    enum Reason: String, Codable, CaseIterable {
        case invalidCode, expired, invalidAddress, identity, denied, timeout, offline
        case refused, closed, transport, authentication, storage, protocolError
        case unsupported, remoteRejected, stale, busy, cameraUnavailable, other
    }

    struct Entry: Identifiable, Codable, Equatable {
        let id: Int
        let date: Date
        let event: Event
        let outcome: Outcome
        let route: RemoteRoute?
        let reason: Reason?
        let value: Int?
    }

    private struct History: Codable {
        let omittedCount: Int
        let entries: [Entry]
    }

    private struct Report: Encodable {
        let schemaVersion = 1
        let generatedAt: Date
        let appVersion: String
        let build: String
        let osVersion: String
        let storageFailed: Bool
        let omittedCount: Int
        let entries: [Entry]
    }

    private(set) var entries: [Entry] = []
    private(set) var omittedCount = 0
    private(set) var storageFailed = false
    private let file: URL?
    private let now: () -> Date
    @ObservationIgnored private var unreadableHistory = false

    static func persistent() -> PhoneDiagnostics {
        PhoneDiagnostics(directory: URL.applicationSupportDirectory.appending(path: "PhoneDiagnostics", directoryHint: .isDirectory))
    }

    /// The default journal is memory-only. Tests supply their own directory and clock.
    init(directory: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.file = directory?.appendingPathComponent("events.json")
        self.now = now
        guard let file else { return }
        do {
            let metadata = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard metadata.isRegularFile == true, let size = metadata.fileSize, size <= 128 * 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let history = try JSONDecoder().decode(History.self, from: Data(contentsOf: file))
            guard history.entries.count <= Self.capacity, history.omittedCount >= 0,
                  history.omittedCount < Int.max / 2,
                  history.entries.enumerated().allSatisfy({ $0.element.id == history.omittedCount + $0.offset + 1 })
            else { throw CocoaError(.fileReadCorruptFile) }
            entries = history.entries
            omittedCount = history.omittedCount
            pruneExpired()
        } catch CocoaError.fileReadNoSuchFile {
            // First launch or explicitly cleared.
        } catch {
            // Don't let the next launch event replace an unreadable history.
            // Continue in memory until explicit clear or a successful reopen.
            unreadableHistory = true
            storageFailed = true
        }
    }

    func record(_ event: Event, _ outcome: Outcome, route: RemoteRoute? = nil,
                reason: Reason? = nil, value: Int? = nil) {
        let date = now()
        let id = omittedCount + entries.count + 1
        entries.append(Entry(id: id, date: date, event: event, outcome: outcome,
                             route: route, reason: reason, value: value))
        prune(at: date)
        save()
    }

    func pruneExpired() {
        if prune(at: now()) { save() }
    }

    @discardableResult
    func clear() -> Bool {
        if let file {
            do {
                // Query the current file type on every retry. URL resource values can
                // be cached after another item has replaced the file at this path.
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                // Already absent.
            } catch {
                // A failed deletion must leave the visible history available for retry.
                storageFailed = true
                return false
            }
        }
        entries.removeAll()
        omittedCount = 0
        unreadableHistory = false
        storageFailed = false
        return true
    }

    func report() throws -> Data {
        let date = now()
        if prune(at: date) { save() }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let report = Report(generatedAt: date,
                            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                            storageFailed: storageFailed, omittedCount: omittedCount, entries: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return try encoder.encode(report)
    }

    @discardableResult
    private func prune(at date: Date) -> Bool {
        let cutoff = date.addingTimeInterval(-Double(Self.retentionDays * 86_400))
        // Keep a contiguous suffix even if the device's wall clock went backwards.
        let expired = entries.lastIndex(where: { $0.date < cutoff || $0.date > date }).map { $0 + 1 } ?? 0
        let dropped = max(expired, entries.count - Self.capacity)
        guard dropped > 0 else { return false }
        omittedCount += dropped
        entries.removeFirst(dropped)
        return true
    }

    /// Each event is a bounded, atomic replacement. No deferred writer can
    /// restore an earlier batch after the user clears the log.
    private func save() {
        guard let file, !unreadableHistory else { return }
        do {
            var directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var options: Data.WritingOptions = .atomic
            #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            let data = try JSONEncoder().encode(History(omittedCount: omittedCount, entries: entries))
            try data.write(to: file, options: options)
            storageFailed = false
        } catch {
            storageFailed = true
        }
    }
}
