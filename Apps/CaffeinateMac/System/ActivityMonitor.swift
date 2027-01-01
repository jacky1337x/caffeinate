import CaffeinateCore
import Foundation
import Observation

enum MonitorAlert: String, CaseIterable, Identifiable {
    case sleepRestore, shieldFailure, assertionFailure, displayLoss, observationGap
    case taskFailed, taskWaiting, taskStale

    var id: String { rawValue }
    var title: String {
        switch self {
        case .sleepRestore: String(localized: "System sleep change not confirmed")
        case .shieldFailure: String(localized: "Keep-alive display unavailable")
        case .assertionFailure: String(localized: "A power assertion was not granted")
        case .displayLoss: String(localized: "External display disconnected")
        case .observationGap: String(localized: "Monitoring gap detected")
        case .taskFailed: String(localized: "A task reported a failure")
        case .taskWaiting: String(localized: "A task needs attention in its original tool")
        case .taskStale: String(localized: "A task has stopped reporting")
        }
    }

    var isPowerAlert: Bool { self == .sleepRestore || self == .shieldFailure || self == .assertionFailure }
}

extension AgentTaskRecord {
    var statusLabel: String {
        if stale { return String(localized: "Out of date") }
        switch report.state {
        case .running: return String(localized: "Running")
        case .waiting: return String(localized: "Waiting for input")
        case .succeeded: return String(localized: "Succeeded")
        case .failed: return String(localized: "Failed")
        case .cancelled: return String(localized: "Cancelled")
        }
    }
}

struct ActivityEntry: Identifiable {
    enum Source: String, CaseIterable, Identifiable {
        case displays, power, system, tasks, remote, automation
        var id: String { rawValue }

        var label: String {
            switch self {
            case .displays: String(localized: "Displays")
            case .power: String(localized: "Power")
            case .system: String(localized: "System")
            case .tasks: String(localized: "Tasks")
            case .remote: String(localized: "Remote")
            case .automation: String(localized: "Automation")
            }
        }
        var icon: String {
            switch self {
            case .displays: "display.2"
            case .power: "bolt.shield"
            case .system: "desktopcomputer"
            case .tasks: "checklist"
            case .remote: "iphone.radiowaves.left.and.right"
            case .automation: "switch.2"
            }
        }
    }

    enum Level { case info, warning, recovery }
    let id = UUID()
    let timestamp: Date
    let source: Source
    let level: Level
    let title: String
    let detail: String
    let taskID: String?
}

/// Session history is local. Only aggregates are eligible for a shared summary.
/// One interval spans overlapping absences of specific physical display IDs.
/// New IDs, virtual displays and failed reads cannot prove a recovery.
@MainActor
@Observable
final class ActivityMonitor {
    static let capacity = 256
    private(set) var entries: [ActivityEntry] = []
    private(set) var alerts: [MonitorAlert] = []
    private(set) var interruptions = 0
    private(set) var missingCount: Int?
    private(set) var lossStartedAt: Date?
    private(set) var lastGapMilliseconds: Int64?
    @ObservationIgnored private var previousIDs: Set<UInt32>?
    @ObservationIgnored private var missingIDs = Set<UInt32>()
    @ObservationIgnored private var started: ContinuousClock.Instant?
    @ObservationIgnored private var lastProgressTask: String?
    @ObservationIgnored private var previousRules: [String: String] = [:]
    @ObservationIgnored private var lastNotice: [MonitorAlert: ContinuousClock.Instant] = [:]
    @ObservationIgnored var onAlert: ((MonitorAlert) -> Void)?

    func add(_ source: ActivityEntry.Source, _ title: String, detail: String = "",
             level: ActivityEntry.Level = .info, at date: Date = Date(), taskID: String? = nil) {
        lastProgressTask = nil
        entries.insert(.init(timestamp: date, source: source, level: level, title: title,
                             detail: detail, taskID: taskID), at: 0)
        if entries.count > Self.capacity { entries.removeLast() }
    }

    func observeDisplays(_ displays: [DisplayInfo]?, now: Date = Date(), instant: ContinuousClock.Instant = .now) {
        guard let displays else {
            if missingCount != nil {
                add(.displays, String(localized: "Display list unavailable"), at: now)
                missingCount = nil
            }
            return
        }
        let current = Set(displays.filter { !$0.isBuiltin && !$0.isVirtual }.map(\.id))
        defer {
            previousIDs = current
            if missingCount != missingIDs.count { missingCount = missingIDs.count }
        }
        guard let previousIDs else { return }
        if missingCount == nil { add(.displays, String(localized: "Display list available again"), at: now) }
        let lost = previousIDs.subtracting(current)
        let returned = current.intersection(missingIDs)
        guard !lost.isEmpty || !returned.isEmpty else { return }
        let starting = missingIDs.isEmpty
        missingIDs.subtract(returned)
        missingIDs.formUnion(lost)
        if starting {
            interruptions += 1
            started = instant
            lossStartedAt = now
        }
        let number = String(interruptions)
        if missingIDs.isEmpty {
            let span = (started ?? instant).duration(to: instant).components
            let seconds = (Double(span.seconds) + Double(span.attoseconds) / 1.0e18)
                .formatted(.number.precision(.fractionLength(1...2)))
            add(.displays, String(localized: "Display interruption #\(number) ended"),
                detail: String(localized: "All missing displays returned after \(seconds) s."),
                level: .recovery, at: now)
            lossStartedAt = nil
            started = nil
        } else {
            let count = String(missingIDs.count)
            add(.displays, String(localized: "Display interruption #\(number)"),
                detail: String(localized: "Missing external displays: \(count)"),
                level: lost.isEmpty ? .info : .warning, at: now)
        }
    }

    /// The user can deliberately accept a new dock arrangement. Do not log this as a recovery.
    func acceptArrangement() {
        guard missingCount != nil, !missingIDs.isEmpty else { return }
        missingIDs.removeAll()
        missingCount = 0
        lossStartedAt = nil
        started = nil
        add(.displays, String(localized: "Current display arrangement accepted"))
    }

    func record(_ event: DisplayEvent) {
        let source: ActivityEntry.Source
        switch event.kind {
        case .displayConnected, .displayDisconnected, .displayReconfigured,
             .virtualDisplayMounted, .virtualDisplayUnmounted: source = .displays
        case .remoteCommandExecuted: source = .remote
        case .screenLocked, .screenUnlocked: source = .system
        default: source = .power
        }
        add(source, event.title, detail: event.detail, at: event.timestamp)
    }

    func record(_ signal: PowerDiagnostics.Signal) {
        switch signal {
        case .sample: break
        case .systemWillSleep: add(.system, String(localized: "Mac preparing to sleep"))
        case .systemDidWake: add(.system, String(localized: "Mac woke up"))
        case .screensDidSleep: add(.system, String(localized: "Displays went to sleep"))
        case .screensDidWake: add(.system, String(localized: "Displays woke up"))
        }
    }

    func recordGap(_ milliseconds: Int64) {
        lastGapMilliseconds = milliseconds
        let seconds = (Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))
        add(.system, MonitorAlert.observationGap.title, detail: String(localized: "Gap of \(seconds) s"), level: .warning)
    }

    func acknowledgeGap() { lastGapMilliseconds = nil }

    func recordRules(_ rules: [String: String]) {
        guard rules != previousRules else { return }
        previousRules = rules
        let names = Set(rules.values).sorted().joined(separator: ", ")
        add(.automation, names.isEmpty ? String(localized: "No rule is currently in control")
            : String(localized: "Active rules changed"), detail: names)
    }

    func recordTask(_ record: AgentTaskRecord, progressOnly: Bool = false) {
        // Collapse consecutive progress updates for one task. A power or display
        // event in between leaves both observations on the timeline.
        if progressOnly, lastProgressTask == record.id, entries.first?.taskID == record.id {
            entries.removeFirst()
        }
        let progress = record.stale ? nil : record.report.progress
        let detail = record.id + (progress.map { " · " + (Double($0) / 100).formatted(.percent) } ?? "")
        if progressOnly {
            add(.tasks, record.statusLabel, detail: detail, at: record.updatedAt, taskID: record.id)
            lastProgressTask = record.id
            return
        }
        let attention = record.stale || [.failed, .waiting].contains(record.report.state)
        let level: ActivityEntry.Level = attention ? .warning : (record.report.state == .succeeded ? .recovery : .info)
        add(.tasks, record.statusLabel, detail: detail, level: level,
            at: record.stale ? Date() : record.updatedAt, taskID: record.id)
    }

    func forgetTasks(id: String? = nil) {
        entries.removeAll { $0.source == .tasks && (id == nil || id == $0.taskID) }
    }

    func reconcile(tasks: [AgentTaskRecord], failedSleep: Bool, failedShield: Bool, failedAssertion: Bool,
                   instant: ContinuousClock.Instant = .now) {
        var active = Set<MonitorAlert>()
        if failedSleep { active.insert(.sleepRestore) }
        if failedShield { active.insert(.shieldFailure) }
        if failedAssertion { active.insert(.assertionFailure) }
        if !missingIDs.isEmpty { active.insert(.displayLoss) }
        if lastGapMilliseconds != nil { active.insert(.observationGap) }
        for task in tasks {
            if task.stale { active.insert(.taskStale) }
            else if task.report.state == .failed { active.insert(.taskFailed) }
            else if task.report.state == .waiting { active.insert(.taskWaiting) }
        }
        let next = MonitorAlert.allCases.filter { active.contains($0) }
        guard next != alerts else { return }
        let previous = alerts
        alerts = next
        for kind in previous where kind.isPowerAlert && !active.contains(kind) {
            add(.power, String(localized: "Alert cleared"), detail: kind.title, level: .recovery)
        }
        for kind in next where !previous.contains(kind) {
            if kind.isPowerAlert { add(.power, kind.title, level: .warning) }
            if let last = lastNotice[kind], last.duration(to: instant) < .seconds(60) { continue }
            lastNotice[kind] = instant
            onAlert?(kind)
        }
    }
}
