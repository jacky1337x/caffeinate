import Foundation

/// Aggregates only. Agent task identities, titles, progress messages and
/// individual network interfaces stay on the Mac.
public struct MonitoringSummary: Codable, Equatable, Sendable {
    public let sampledAt: Date
    public let cpuPercent: Double?
    public let usedMemoryBytes: UInt64?
    public let totalMemoryBytes: UInt64?
    public let receivedBytesPerSecond: Double?
    public let sentBytesPerSecond: Double?
    public let runningTasks: Int?
    public let waitingTasks: Int?
    public let failedTasks: Int?
    public let staleTasks: Int?
    /// Stable codes, localized on the receiving device. A newer code must
    /// not prevent an older client from decoding the rest of the snapshot.
    public let activeAlerts: [String]
    public let displayInterruptions: Int
    public let disconnectedDisplays: Int?

    public init(sampledAt: Date, cpuPercent: Double?, usedMemoryBytes: UInt64?, totalMemoryBytes: UInt64?,
                receivedBytesPerSecond: Double?, sentBytesPerSecond: Double?,
                runningTasks: Int?, waitingTasks: Int?, failedTasks: Int?, staleTasks: Int?,
                activeAlerts: [String], displayInterruptions: Int, disconnectedDisplays: Int?) {
        self.sampledAt = sampledAt
        self.cpuPercent = cpuPercent
        self.usedMemoryBytes = usedMemoryBytes
        self.totalMemoryBytes = totalMemoryBytes
        self.receivedBytesPerSecond = receivedBytesPerSecond
        self.sentBytesPerSecond = sentBytesPerSecond
        self.runningTasks = runningTasks
        self.waitingTasks = waitingTasks
        self.failedTasks = failedTasks
        self.staleTasks = staleTasks
        self.activeAlerts = activeAlerts
        self.displayInterruptions = displayInterruptions
        self.disconnectedDisplays = disconnectedDisplays
    }
}
