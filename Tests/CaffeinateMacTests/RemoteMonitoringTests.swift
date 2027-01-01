import CaffeinateCore
import Foundation
import Testing

struct RemoteMonitoringTests {
    private let mac = UUID()
    private let macTime = Date(timeIntervalSince1970: 1_800_000_000)
    private let received = Date(timeIntervalSince1970: 1_800_036_000)

    private func sample(at timestamp: Date, age: TimeInterval? = 0) -> MacPowerSnapshot {
        let summary = age.map { age in
            MonitoringSummary(
                sampledAt: timestamp.addingTimeInterval(-age), cpuPercent: 30, usedMemoryBytes: nil,
                totalMemoryBytes: nil, receivedBytesPerSecond: nil, sentBytesPerSecond: nil,
                runningTasks: nil, waitingTasks: nil, failedTasks: nil, staleTasks: nil,
                activeAlerts: ["displayLoss"], displayInterruptions: 1, disconnectedDisplays: 2
            )
        }
        return MacPowerSnapshot(
            deviceId: mac, hostName: "Test", modelIdentifier: "Test", osVersion: "Test",
            timestamp: timestamp, awakeMode: .off, clamshellStrategy: .virtualDisplayOnLock,
            displayAssertionActive: false, idleAssertionActive: false, virtualDisplayActive: false,
            systemSleepDisabled: false, expiresAt: nil, isScreenLocked: false, lockedSince: nil,
            idleSeconds: 0, isClamshellClosed: false, isOnACPower: true, batteryPercent: nil,
            isCharging: false, autoRevertOnBattery: true, displays: [], recentEvents: [],
            displayDropoutCount: 2, connectedClientsCount: 1, pairedClientsCount: 1, monitoring: summary
        )
    }

    @Test func ageUsesElapsedTimeOnEachDeviceAndNeverRenewsAnOldSample() {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(at: macTime, age: 2), now: received)
        #expect(status.currentMonitoring(now: received.addingTimeInterval(12))?.disconnectedDisplays == 2)
        #expect(status.currentMonitoring(now: received.addingTimeInterval(13)) == nil)
        #expect(status.currentMonitoring(now: received.addingTimeInterval(-1)) == nil)
        status.receive(sample(at: macTime.addingTimeInterval(20), age: 22), now: received.addingTimeInterval(20))
        #expect(status.currentMonitoring(now: received.addingTimeInterval(20)) == nil)
        status.receive(sample(at: macTime.addingTimeInterval(21)), now: received.addingTimeInterval(21))
        #expect(status.currentMonitoring(now: received.addingTimeInterval(21))?.cpuPercent == 30)
    }

    @Test func revokedSharingAndConnectionChangesRemoveMonitoringImmediately() throws {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(at: macTime), now: received)
        #expect(status.currentMonitoring(now: received)?.activeAlerts == ["displayLoss"])
        status.receive(sample(at: macTime.addingTimeInterval(1), age: nil), now: received)
        status.receive(sample(at: macTime), now: received)
        #expect(status.currentMonitoring(now: received) == nil)
        status.receive(sample(at: macTime.addingTimeInterval(2)), now: received)
        let pending = status.beginRefresh()
        let refresh = try #require(pending)
        let fresh = sample(at: macTime.addingTimeInterval(3))
        status.receive(fresh, now: received)
        #expect(status.currentMonitoring(now: received) == nil)
        status.finishRefresh(refresh, with: fresh, now: received)
        #expect(status.currentMonitoring(now: received) != nil)
        status.disconnect()
        #expect(status.lastSync == received && status.currentMonitoring(now: received) == nil)
        status.connect(UUID())
        status.receive(fresh, now: received)
        #expect(status.lastSync == nil && status.currentMonitoring(now: received) == nil)
    }
}
