import CaffeinateCore
import Foundation
import Testing

struct RemotePerformanceTests {
    private let mac = UUID()
    private let macTime = Date(timeIntervalSince1970: 1_800_000_000)
    private let phoneTime = Date(timeIntervalSince1970: 1_799_964_000)

    private func report(_ time: TimeInterval, sampledAt: TimeInterval? = nil,
                        cpu: Double? = 10, received: Double? = nil, shared: Bool = true) -> MacPowerSnapshot {
        let summary = MonitoringSummary(
            sampledAt: macTime.addingTimeInterval(sampledAt ?? time), cpuPercent: cpu,
            usedMemoryBytes: nil, totalMemoryBytes: nil, receivedBytesPerSecond: received, sentBytesPerSecond: nil,
            runningTasks: 2, waitingTasks: nil, failedTasks: nil, staleTasks: nil, activeAlerts: [],
            displayInterruptions: 0, disconnectedDisplays: 0
        )
        return MacPowerSnapshot(
            deviceId: mac, hostName: "Mac", modelIdentifier: "Test", osVersion: "Test",
            timestamp: macTime.addingTimeInterval(time), awakeMode: .off, clamshellStrategy: .virtualDisplayOnLock,
            displayAssertionActive: false, idleAssertionActive: false, virtualDisplayActive: false,
            systemSleepDisabled: false, expiresAt: nil, isScreenLocked: false, lockedSince: nil,
            idleSeconds: 0, isClamshellClosed: false, isOnACPower: true, batteryPercent: nil,
            isCharging: false, autoRevertOnBattery: true, displays: [], recentEvents: [],
            displayDropoutCount: 0, connectedClientsCount: 1, pairedClientsCount: 1,
            monitoring: shared ? summary : nil
        )
    }

    @Test func historyKeepsSixtySamplesAndReplacesDuplicates() {
        var status = RemoteStatus()
        status.connect(mac)
        for i in 0...65 {
            let time = Double(i * 2)
            status.receive(report(time), now: phoneTime.addingTimeInterval(time))
        }
        status.receive(report(131, sampledAt: 130, cpu: 75), now: phoneTime.addingTimeInterval(131))
        #expect(status.monitoringHistory.count == 60)
        #expect(status.monitoringHistory.map(\.sampledAt) == (6...65).map { macTime.addingTimeInterval(Double($0 * 2)) })
        #expect(status.monitoringHistory.last?.cpuPercent == 75)
        #expect(status.currentMonitoring(now: phoneTime.addingTimeInterval(144))?.cpuPercent == 75)
        #expect(status.currentMonitoring(now: phoneTime.addingTimeInterval(145)) == nil)
    }

    @Test func aGapOnEitherDeviceStartsANewSeries() {
        var status = RemoteStatus()
        status.connect(mac)
        for i in 0...30 {
            let time = Double(i * 5)
            status.receive(report(time), now: phoneTime.addingTimeInterval(time))
        }
        #expect(status.monitoringHistory.count == 25)
        status.receive(report(156), now: phoneTime.addingTimeInterval(151))
        #expect(status.monitoringHistory.count == 1)
        status.receive(report(158), now: phoneTime.addingTimeInterval(157))
        #expect(status.monitoringHistory.count == 1)
        #expect(status.monitoringHistory.last?.sampledAt == macTime.addingTimeInterval(158))
    }

    @Test func invalidSummariesCannotMoveTheChartBackwardsOrReviveAnExpiredSample() {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(report(0), now: phoneTime)
        status.receive(report(2), now: phoneTime.addingTimeInterval(2))
        status.receive(report(3, sampledAt: 1), now: phoneTime.addingTimeInterval(3))
        #expect(status.currentMonitoring(now: phoneTime.addingTimeInterval(3)) == nil)
        #expect(status.monitoringHistory.isEmpty)
        status.receive(report(4, sampledAt: 6), now: phoneTime.addingTimeInterval(4))
        #expect(status.monitoringHistory.isEmpty)
        status.receive(report(5), now: phoneTime.addingTimeInterval(5))
        #expect(status.monitoringHistory.map(\.sampledAt) == [0, 2, 5].map { macTime.addingTimeInterval($0) })
        // The duplicate spent fourteen seconds in transit after the first
        // reading. Its newer envelope must not grant another fresh interval.
        status.receive(report(6, sampledAt: 5), now: phoneTime.addingTimeInterval(20))
        #expect(status.currentMonitoring(now: phoneTime.addingTimeInterval(20)) == nil)
        #expect(status.monitoringHistory.isEmpty)
    }

    @Test func refreshHidesHistoryUntilTheCurrentReplyAndDisconnectDropsIt() throws {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(report(0), now: phoneTime)
        let first = status.beginRefresh()
        let second = status.beginRefresh()
        let superseded = try #require(first)
        let current = try #require(second)
        status.receive(report(1), now: phoneTime.addingTimeInterval(1))
        status.finishRefresh(superseded, with: report(1), now: phoneTime.addingTimeInterval(1))
        #expect(status.monitoringHistory.isEmpty && status.currentMonitoring(now: phoneTime) == nil)
        status.finishRefresh(current, with: report(2), now: phoneTime.addingTimeInterval(2))
        #expect(status.monitoringHistory.count == 2)
        let pending = status.beginRefresh()
        let interrupted = try #require(pending)
        status.disconnect()
        status.connect(mac)
        status.finishRefresh(interrupted, with: report(3), now: phoneTime.addingTimeInterval(3))
        status.receive(report(4), now: phoneTime.addingTimeInterval(4))
        #expect(status.monitoringHistory.count == 1)
        status.select(UUID())
        #expect(status.monitoringHistory.isEmpty)
    }

    @Test func disablingPerformanceOrSharingClearsTheSeriesImmediately() {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(report(0, cpu: nil, received: 0), now: phoneTime)
        #expect(status.monitoringHistory.last?.receivedBytesPerSecond == 0)
        status.receive(report(1, cpu: nil), now: phoneTime.addingTimeInterval(1))
        #expect(status.monitoringHistory.isEmpty)
        #expect(status.currentMonitoring(now: phoneTime.addingTimeInterval(1))?.runningTasks == 2)
        status.receive(report(2), now: phoneTime.addingTimeInterval(2))
        #expect(status.monitoringHistory.count == 1)
        status.receive(report(3, shared: false), now: phoneTime.addingTimeInterval(3))
        #expect(status.monitoringHistory.isEmpty && status.currentMonitoring(now: phoneTime.addingTimeInterval(3)) == nil)
    }
}
