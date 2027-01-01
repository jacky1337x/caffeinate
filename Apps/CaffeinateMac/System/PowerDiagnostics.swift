import CaffeinateCore
import Foundation
import Observation

/// Local, bounded history. Only these fields can enter an exported report.
/// Never serialize a network snapshot, display name, peer or event description.
@MainActor
@Observable
final class PowerDiagnostics {
    enum Signal: String, Encodable, Sendable {
        case sample, systemWillSleep, systemDidWake, screensDidSleep, screensDidWake
    }

    struct State: Encodable, Equatable, Sendable {
        let mode: AwakeMode
        let strategy: ClamshellStrategy
        let onAC: Bool
        let batteryProtection: Bool
        let lidClosed: Bool
        let locked: Bool
        let lockPending: Bool
        let externalDisplayCount: Int?
        let builtInDisplayCount: Int?
        var workDisplayCount: Int = 0
        var displayInterruptions: Int = 0
        var missingExternalDisplays: Int? = nil
        let externalDisconnects: Int
        let virtualDisplay: VirtualDisplayState
        let idleAssertion: Bool
        let displayAssertion: Bool
        let acSystemAssertion: Bool
        let displayRequested: Bool
        let systemSleepDisabled: Bool?
        let sleepChangeInProgress: Bool
        let sleepChangeFailed: Bool
        let sleepRecoveryMarker: Bool
    }

    struct Entry: Encodable, Identifiable, Sendable {
        let id: Int
        let timestamp: Date
        let elapsedMilliseconds: Int64
        let observationGapMilliseconds: Int64?
        let signal: Signal
        let state: State
    }

    struct Report: Encodable, Sendable {
        let version = 1
        let model: String
        let osVersion: String
        let generatedAt: Date
        let startedAt: Date
        let systemSleepNotices: Int
        let observationGaps: Int
        let omittedEntries: Int
        let entries: [Entry]

        func json() throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(self)
        }
    }

    static let capacity = 256
    private(set) var entries: [Entry] = []
    private(set) var systemSleepNotices = 0
    private(set) var observationGaps = 0
    @ObservationIgnored private var start: ContinuousClock.Instant?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var previous: ContinuousClock.Instant?

    func record(_ state: State, signal: Signal = .sample,
                now: Date = Date(), instant: ContinuousClock.Instant = .now) {
        let interval = previous?.duration(to: instant) ?? .zero
        previous = instant
        // The application timer normally ticks once per second. A gap can
        // indicate suspension or a busy run loop. Only macOS reports sleep.
        let gap = interval >= .seconds(5) ? Self.milliseconds(interval) : nil
        guard signal != .sample || gap != nil || entries.last?.state != state else { return }
        if gap != nil { observationGaps += 1 }
        if signal == .systemWillSleep { systemSleepNotices += 1 }
        if start == nil {
            start = instant
            startedAt = now
        }
        let entry = Entry(
            id: (entries.last?.id ?? 0) + 1, timestamp: now,
            elapsedMilliseconds: Self.milliseconds((start ?? instant).duration(to: instant)),
            observationGapMilliseconds: gap, signal: signal, state: state
        )
        if entries.count == Self.capacity { entries.removeFirst() }
        entries.append(entry)
    }

    func report(model: String, osVersion: String, now: Date = Date()) -> Report {
        Report(model: model, osVersion: osVersion, generatedAt: now, startedAt: startedAt ?? now,
               systemSleepNotices: systemSleepNotices, observationGaps: observationGaps,
               omittedEntries: (entries.first?.id ?? 1) - 1, entries: entries)
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
    }
}
