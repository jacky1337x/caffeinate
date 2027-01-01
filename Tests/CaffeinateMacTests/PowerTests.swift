import CaffeinateCore
import Foundation
import Testing

@MainActor
struct PowerTests {
    @Test func systemLockAndPowerTransitions() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        #expect(!rig.app.isVirtualDisplayActive)
        rig.send(ac: true, locked: true)
        rig.send(ac: true, locked: true)
        #expect(rig.created == 1)
        #expect(rig.app.snapshot.isScreenLocked && rig.app.snapshot.virtualDisplayActive)
        rig.send(ac: false, locked: true)
        #expect(!rig.app.isVirtualDisplayActive)
        #expect(!rig.assertions.isSystemAssertionActive)
        rig.send(ac: true, locked: true)
        #expect(rig.app.isVirtualDisplayActive)
        rig.send(ac: true, locked: false)
        #expect(!rig.app.isVirtualDisplayActive)
        rig.send(ac: false, locked: true)
        rig.send(ac: false, locked: false)
        rig.send(ac: true, locked: false)
        #expect(!rig.app.isVirtualDisplayActive)
    }

    @Test func failedOrUnconfirmedLockReleasesPreflight() async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.lockAccepted = false
        #expect(!rig.app.lockScreen())
        #expect(!rig.keeper.isActive)
        rig.lockAccepted = true
        #expect(rig.app.lockScreen(triggeredBy: "phone"))
        #expect(rig.keeper.isActive && !rig.app.snapshot.isScreenLocked)
        try await Task.sleep(for: .milliseconds(40))
        #expect(!rig.app.isLockPending && !rig.keeper.isActive)
        #expect(rig.app.lockScreen())
        rig.send(ac: true, locked: true)
        #expect(!rig.app.isLockPending && rig.keeper.isActive)
    }

    @Test func independentDisplayAssertionAndTimer() {
        let rig = PowerRig()
        rig.app.setAwakeMode(.standard)
        rig.app.setKeepDisplayAwake(true)
        #expect(rig.held.count == 3)
        rig.app.setKeepDisplayAwake(false)
        #expect(!rig.app.snapshot.displayAssertionActive && rig.app.snapshot.idleAssertionActive)
        rig.send(ac: false, locked: true)
        #expect(rig.held.count == 1)
        rig.send(ac: true, locked: true)
        #expect(rig.held.count == 2)
        rig.app.setAwakeMode(.clamshellShield, duration: .minutes(30))
        #expect(rig.keeper.isActive)
        rig.app.handleTick(now: .now.addingTimeInterval(1900))
        #expect(rig.app.snapshot.awakeMode == .off && rig.held.isEmpty && !rig.keeper.isActive)
        rig.app.setAwakeMode(.clamshellShield, strategy: .virtualDisplayAlways)
        rig.app.setAwakeMode(.standard)
        #expect(!rig.keeper.isActive)
        rig.app.shutdown()
        #expect(rig.held.isEmpty)
    }

    @Test func staleTerminationAndBoundedRetry() async throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.send(ac: true, locked: true)
        rig.send(ac: true, locked: false)
        rig.send(ac: true, locked: true)
        let old = try #require(rig.callbacks.first)
        old()
        await Task.yield()
        #expect(rig.keeper.activeDisplayID == 2)
        rig.failMount = true
        rig.callbacks[1]()
        try await Task.sleep(for: .milliseconds(90))
        #expect(!rig.keeper.isActive && rig.keeper.error != nil)
        #expect(rig.app.snapshot.virtualDisplayState == .failed)
        #expect(rig.created == 4)
        rig.failMount = false
        rig.app.retryDisplay()
        #expect(rig.keeper.isActive && rig.keeper.error == nil)
    }

    @Test func createdDisplayIsNotProofOfOnlineStatus() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.online = false
        rig.send(ac: true, locked: true)
        #expect(!rig.app.snapshot.virtualDisplayActive && rig.keeper.isPreparing)
        rig.online = true
        rig.sample.idleSeconds += 1
        rig.monitor.refreshNow()
        #expect(rig.app.snapshot.virtualDisplayActive)
    }

    @Test func delayedAuthorizationDuringUnplug() async throws {
        let rig = PowerRig()
        rig.delayNextWrite = true
        rig.app.setAwakeMode(.clamshellShield, strategy: .hybrid)
        try await rig.waitForWrite()
        rig.send(ac: false, locked: true)
        rig.pausedWrite?.resume()
        await rig.sleep.waitUntilSettled()
        #expect(rig.writes == [true, false])
        #expect(rig.disabled == false && !rig.app.canRestoreSystemSleep)
        #expect(!rig.keeper.isActive)
        rig.app.shutdown()
    }

    @Test func shutdownWaitsForAuthorization() async throws {
        let rig = PowerRig()
        rig.delayNextWrite = true
        rig.app.setAwakeMode(.clamshellShield, strategy: .systemDisableSleep)
        try await rig.waitForWrite()
        Task { @MainActor in rig.pausedWrite?.resume() }
        let restored = await rig.app.prepareForTermination()
        #expect(restored && rig.disabled == false && rig.held.isEmpty)
        #expect(rig.writes == [true, false])
        rig.app.shutdown()
    }

    @Test func noOwnershipOfExistingOrUnknownSetting() async {
        for value: Bool? in [true, nil] {
            let rig = PowerRig()
            rig.disabled = value
            rig.app.setAwakeMode(.clamshellShield, strategy: .systemDisableSleep)
            await rig.sleep.waitUntilSettled()
            #expect(!rig.app.canRestoreSystemSleep)
            if value == nil { #expect(rig.app.sleepError != nil) }
            rig.app.shutdown()
            #expect(rig.writes.isEmpty)
        }
    }

    @Test func cancelledRestoreStaysVisibleUntilRetry() async {
        let rig = PowerRig()
        rig.app.setAwakeMode(.clamshellShield, strategy: .systemDisableSleep)
        await rig.sleep.waitUntilSettled()
        rig.deny = true
        rig.send(ac: false, locked: true)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.canRestoreSystemSleep && rig.app.sleepError != nil)
        rig.deny = false
        rig.app.retrySleepChange()
        await rig.sleep.waitUntilSettled()
        #expect(!rig.app.canRestoreSystemSleep && rig.disabled == false)
        rig.app.shutdown()
    }
    @Test func remoteLockRequiresFreshStatusFromTheRightMac() {
        let rig = PowerRig()
        let other = PowerRig()
        defer {
            rig.app.shutdown()
            other.app.shutdown()
        }
        var status = RemoteStatus()
        let initial = rig.app.snapshot
        status.connect(initial.deviceId)
        #expect(status.beginLock() == false)
        status.receive(initial)
        #expect(status.beginLock() == true)
        #expect(status.beginLock() == false)
        status.receive(rig.app.snapshot)
        #expect(status.lock == .pending)
        other.send(ac: true, locked: true)
        status.receive(other.app.snapshot)
        #expect(status.lock == .pending)
        rig.send(ac: true, locked: true)
        status.receive(rig.app.snapshot)
        #expect(status.lock == .confirmed)
        status.receive(initial)
        #expect(status.snapshot?.isScreenLocked == true)
        rig.send(ac: true, locked: false)
        status.receive(rig.app.snapshot)
        #expect(status.lock == .idle)
    }

    @Test func remoteLockInterruptionNeverResends() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        var status = RemoteStatus()
        let first = rig.app.snapshot
        let time = Date()
        status.connect(first.deviceId)
        status.receive(first, now: time)
        #expect(status.beginLock() == true)
        status.disconnect()
        status.receive(rig.app.snapshot)
        #expect(status.lock == .unknown && status.snapshot == nil)
        #expect(status.lastSync == time && status.lastHost == first.hostName)
        status.connect(first.deviceId)
        #expect(status.lock == .idle && !status.beginLock())
        status.receive(rig.app.snapshot)
        #expect(status.beginLock() == true)
        status.endPendingLock()
        #expect(status.lock == .unknown)
        #expect(status.beginLock() == true)
        status.endPendingLock(rejected: true)
        #expect(status.lock == .idle)
    }

    @Test func interruptedSleepChangeRecoversBeforeReapplyingStrategy() async {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        rig.defaults.set(true, forKey: "caffeinate.sleepDisabledByApp")
        rig.defaults.set(ClamshellStrategy.hybrid.rawValue, forKey: "caffeinate.clamshellStrategy")
        rig.disabled = true
        let controller = SystemSleepController(defaults: rig.defaults, read: { rig.disabled },
                                               writeSynchronously: { _ in Issue.record("Unexpected fallback") }, write: {
            rig.writes.append($0)
            rig.disabled = $0
        })
        let app = AppState(defaults: rig.defaults, storage: InMemorySecureStorage(), monitor: SystemMonitor { SystemTelemetry(isOnACPower: true) },
                           assertions: rig.assertions, keeper: rig.keeper, sleep: controller)
        app.bootstrap()
        await controller.waitUntilSettled()
        #expect(rig.writes == [false])
        #expect(!app.canRestoreSystemSleep && rig.disabled == false)
        #expect(app.clamshellStrategy == .virtualDisplayOnLock)
        app.shutdown()
    }
    @Test func terminationFallbackRestoresOnlyOwnedChanges() async {
        let rig = PowerRig()
        rig.app.setAwakeMode(.clamshellShield, strategy: .systemDisableSleep)
        await rig.sleep.waitUntilSettled()
        #expect(rig.app.canRestoreSystemSleep && rig.disabled == true)
        rig.app.shutdown()
        #expect(!rig.app.canRestoreSystemSleep && rig.disabled == false)
        #expect(rig.writes == [true, false])
    }
    @Test func remoteReportIsHistoricalUntilTheSameMacIsReady() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let sample = rig.app.snapshot
        let receivedAt = Date()
        var status = RemoteStatus()
        status.connect(sample.deviceId)
        status.receive(sample, now: receivedAt)
        status.disconnect()
        #expect(status.snapshot == nil)
        #expect(status.lastReport?.awakeMode == sample.awakeMode)
        #expect(status.lastReport?.wasLocked == sample.isScreenLocked)
        #expect(status.lastReport?.receivedAt == receivedAt)
        status.connect(sample.deviceId)
        #expect(status.lastReport?.deviceID == sample.deviceId)
        #expect(status.beginLock() == false)
        status.select(UUID())
        #expect(status.lastReport == nil && status.lastSync == nil)
        status.receive(sample)
        #expect(status.lastReport == nil && status.snapshot == nil)
    }

    @Test func foregroundRefreshRequiresItsOwnResponse() throws {
        let rig = PowerRig()
        let other = PowerRig()
        defer {
            rig.app.shutdown()
            other.app.shutdown()
        }
        let sample = rig.app.snapshot
        var status = RemoteStatus()
        status.connect(sample.deviceId)
        status.receive(sample)
        #expect(status.beginLock() == true)
        let stale = status.beginRefresh()
        let current = status.beginRefresh()
        let oldID = try #require(stale)
        let newID = try #require(current)
        #expect(status.lock == .unknown && status.snapshot == nil)
        status.receive(rig.app.snapshot)
        status.finishRefresh(oldID, with: rig.app.snapshot)
        status.finishRefresh(newID, with: other.app.snapshot)
        #expect(status.snapshot == nil)
        #expect(status.beginLock() == false)
        let fresh = rig.app.snapshot
        status.finishRefresh(newID, with: fresh)
        #expect(status.snapshot == fresh && status.lock == .idle)
        status.disconnect()
        status.connect(sample.deviceId)
        status.finishRefresh(newID, with: fresh)
        #expect(status.snapshot == nil)
    }
}
