import CaffeinateCore
import Foundation

/// Only a live sample can enable controls. The limited, in-memory report
/// deliberately excludes the Mac's recent events, peers and display names.
struct RemoteStatus {
    struct LastReport {
        let deviceID: UUID
        let hostName: String
        let receivedAt: Date
        let awakeMode: AwakeMode
        let wasLocked: Bool?
        let virtualDisplay: String
    }

    enum Lock: Equatable { case idle, pending, confirmed, unknown }

    /// A button represents exactly one operation against the displayed revision.
    /// The local session token also expires on foreground refresh or reconnect.
    struct WorkDisplayRequest: Equatable {
        let target: UUID
        let id: UUID
        let mounted: Bool
        let revision: UUID
        fileprivate let session: UUID
    }

    private(set) var snapshot: MacPowerSnapshot?
    private(set) var lastReport: LastReport?
    private(set) var monitoringHistory: [MonitoringSummary] = []
    private var pausedHistory: [MonitoringSummary]?
    private var latestPerformance: (received: Date, expires: Date)?
    private static let monitoringLifetime: TimeInterval = 15
    private(set) var lock: Lock = .idle
    private var peerID: UUID?
    private var refreshID: UUID?
    private var displaySession = UUID()
    private(set) var pendingDisplay: UUID?
    private(set) var displayResultUnknown = false

    var lastSync: Date? { lastReport?.receivedAt }
    var lastHost: String? { lastReport?.hostName }

    mutating func select(_ id: UUID) {
        disconnect()
        if lastReport?.deviceID != id {
            lastReport = nil
            lock = .idle
            displayResultUnknown = false
        }
    }

    mutating func connect(_ id: UUID) {
        select(id)
        peerID = id
        lock = .idle
    }

    mutating func disconnect() {
        invalidateDisplayRequest()
        clearPerformance()
        peerID = nil
        refreshID = nil
        snapshot = nil
        lock = lock == .pending || lock == .unknown ? .unknown : .idle
    }

    /// Queued pushes from before suspension cannot end a foreground refresh.
    /// Only the response to the matching status request can reopen controls.
    @discardableResult
    mutating func beginRefresh() -> UUID? {
        guard peerID != nil else { return nil }
        endPendingLock()
        invalidateDisplayRequest()
        pausePerformance()
        snapshot = nil
        let id = UUID()
        refreshID = id
        return id
    }

    mutating func finishRefresh(_ id: UUID, with sample: MacPowerSnapshot, now: Date = Date()) {
        guard id == refreshID, sample.deviceId == peerID else { return }
        refreshID = nil
        lock = .idle
        displayResultUnknown = false
        receive(sample, now: now)
    }

    /// Measure elapsed time on the phone. A Mac's wall clock can differ.
    func hasRecentDisplayReport(now: Date = Date()) -> Bool {
        guard let lastSync, snapshot != nil else { return false }
        return (0..<15).contains(now.timeIntervalSince(lastSync))
    }

    /// Only compare timestamps from the same device. A fresh status push
    /// carrying an old sample must not renew the lifetime of that sample.
    func currentMonitoring(now: Date = Date()) -> MonitoringSummary? {
        guard pausedHistory == nil, let snapshot, let summary = snapshot.monitoring, let lastSync else { return nil }
        let timeOnMac = snapshot.timestamp.timeIntervalSince(summary.sampledAt)
        let timeOnPhone = now.timeIntervalSince(lastSync)
        guard timeOnMac >= 0, timeOnPhone >= 0, timeOnMac + timeOnPhone < Self.monitoringLifetime else { return nil }
        if let latestPerformance, now >= latestPerformance.expires { return nil }
        return summary
    }

    private mutating func clearPerformance() {
        monitoringHistory = []
        pausedHistory = nil
        latestPerformance = nil
    }

    // Keep continuity through explicit refreshes without exposing a chart
    // while the phone is waiting for an authoritative sample.
    private mutating func pausePerformance() {
        if pausedHistory == nil { pausedHistory = monitoringHistory }
        monitoringHistory = []
    }

    private mutating func recordPerformance(_ sample: MacPowerSnapshot, now: Date) {
        guard let summary = sample.monitoring,
              summary.cpuPercent != nil || summary.usedMemoryBytes != nil || summary.totalMemoryBytes != nil ||
              summary.receivedBytesPerSecond != nil || summary.sentBytesPerSecond != nil else {
            // Sharing may still be active for tasks and alerts only.
            clearPerformance()
            return
        }
        let previous = pausedHistory?.last ?? monitoringHistory.last
        let sampleGap = previous.map { summary.sampledAt.timeIntervalSince($0.sampledAt) } ?? 0
        let age = sample.timestamp.timeIntervalSince(summary.sampledAt)
        var expires = now.addingTimeInterval(Self.monitoringLifetime - age)
        if sampleGap == 0, let latestPerformance {
            // A delayed correction can replace a point, never extend its life.
            expires = min(expires, latestPerformance.expires)
        }
        guard sampleGap >= 0, age >= 0, now < expires else {
            pausePerformance()
            return
        }

        // Check intervals within each clock. Either device can be suspended,
        // and the two wall clocks need not agree.
        let receiptGap = latestPerformance.map { now.timeIntervalSince($0.received) } ?? 0
        if sampleGap > 5 || !(0...5).contains(receiptGap) {
            clearPerformance()
        } else if let pausedHistory {
            monitoringHistory = pausedHistory
            self.pausedHistory = nil
        }
        latestPerformance = (now, expires)
        if monitoringHistory.last?.sampledAt == summary.sampledAt { monitoringHistory.removeLast() }
        monitoringHistory.append(summary)
        while let first = monitoringHistory.first,
              monitoringHistory.count > 60 || summary.sampledAt.timeIntervalSince(first.sampledAt) > 120 {
            monitoringHistory.removeFirst()
        }
    }

    func displayRequest(for id: UUID, now: Date = Date()) -> WorkDisplayRequest? {
        guard pendingDisplay == nil, !displayResultUnknown, lock != .pending,
              hasRecentDisplayReport(now: now), let snapshot, snapshot.deviceId == peerID,
              let revision = snapshot.workDisplayRevision, let displays = snapshot.workDisplays,
              let display = displays.first(where: { $0.id == id }) else { return nil }
        let mounted: Bool
        switch display.state {
        case .saved, .failed:
            guard display.canMount else { return nil }
            mounted = true
        case .online:
            guard display.canUnmount, display.displayID != nil else { return nil }
            mounted = false
        case .connecting:
            return nil
        }
        return WorkDisplayRequest(target: snapshot.deviceId, id: id, mounted: mounted,
                                  revision: revision, session: displaySession)
    }

    mutating func beginDisplayRequest(_ request: WorkDisplayRequest, now: Date = Date()) -> Bool {
        guard displayRequest(for: request.id, now: now) == request else { return false }
        pendingDisplay = request.id
        displaySession = UUID()
        return true
    }

    mutating func endDisplayRequest() {
        pendingDisplay = nil
    }

    mutating func invalidateDisplayRequest() {
        displaySession = UUID()
        if pendingDisplay != nil { displayResultUnknown = true }
        pendingDisplay = nil
    }

    mutating func beginLock() -> Bool {
        // A user may still request a lock when the reading is unavailable.
        // Only a subsequent confirmed observation can complete that request.
        guard let snapshot, snapshot.observedScreenLocked != true, lock != .pending else { return false }
        lock = .pending
        return true
    }

    mutating func endPendingLock(rejected: Bool = false) {
        if lock == .pending { lock = rejected ? .idle : .unknown }
    }

    mutating func receive(_ sample: MacPowerSnapshot, now: Date = Date()) {
        guard refreshID == nil, sample.deviceId == peerID,
              snapshot.map({ sample.timestamp > $0.timestamp }) ?? true else { return }
        recordPerformance(sample, now: now)
        snapshot = sample
        lastReport = LastReport(deviceID: sample.deviceId, hostName: sample.hostName, receivedAt: now,
                                awakeMode: sample.awakeMode, wasLocked: sample.observedScreenLocked,
                                virtualDisplay: sample.virtualDisplayStatusText)
        if lock == .pending && sample.observedScreenLocked == true { lock = .confirmed }
        if lock == .confirmed && sample.observedScreenLocked != true { lock = .idle }
    }
}
