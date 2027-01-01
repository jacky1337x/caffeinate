import CaffeinateCore
import Foundation
import Testing

struct RemoteObservationTests {
    private let mac = UUID()

    private func sample(_ time: TimeInterval = 0, locked: Bool = false,
                        lockKnown: Bool? = true, lidKnown: Bool? = true, powerKnown: Bool? = true,
                        onAC: Bool = true, displayActive: Bool = false) -> MacPowerSnapshot {
        MacPowerSnapshot(
            deviceId: mac, hostName: "Mac", modelIdentifier: "Test", osVersion: "Test",
            timestamp: Date(timeIntervalSince1970: time),
            awakeMode: .clamshellShield, clamshellStrategy: .virtualDisplayOnLock,
            displayAssertionActive: false, idleAssertionActive: true, virtualDisplayActive: displayActive,
            systemSleepDisabled: false, expiresAt: nil, isScreenLocked: locked, lockedSince: nil,
            idleSeconds: 0, isClamshellClosed: false, isOnACPower: onAC, batteryPercent: nil,
            isCharging: false, autoRevertOnBattery: true, displays: [], recentEvents: [],
            displayDropoutCount: 0, connectedClientsCount: 1, pairedClientsCount: 1,
            lockStateKnown: lockKnown, lidStateKnown: lidKnown, powerSourceKnown: powerKnown
        )
    }

    @Test func olderReportsPreserveTheirOriginalBooleans() throws {
        let legacy = sample(locked: true, lockKnown: nil, lidKnown: nil, powerKnown: nil, onAC: false)
        let data = try JSONEncoder().encode(legacy)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["lockStateKnown", "lidStateKnown", "powerSourceKnown"] {
            #expect(fields[key] == nil)
        }
        let decoded = try JSONDecoder().decode(MacPowerSnapshot.self, from: data)
        #expect(decoded.observedScreenLocked == true)
        #expect(decoded.observedLidClosed == false && decoded.isProtectedAgainstClamshellDropout)
        #expect(decoded.observedACPower == false && decoded.virtualDisplayState == .paused)
    }

    @Test func unknownReadingsSurviveTheWireAndDoNotProveProtection() throws {
        let report = sample(locked: true, lockKnown: false, lidKnown: false, powerKnown: false, onAC: false)
        let data = try WireFraming.makeJSONEncoder().encode(report)
        let decoded = try WireFraming.makeJSONDecoder().decode(MacPowerSnapshot.self, from: data)
        #expect(decoded.observedScreenLocked == nil)
        #expect(decoded.observedLidClosed == nil && !decoded.isProtectedAgainstClamshellDropout)
        #expect(decoded.observedACPower == nil && decoded.virtualDisplayState == .unknown)
        #expect(sample(lockKnown: false).virtualDisplayState == .unknown)
        let online = sample(lockKnown: false, lidKnown: false, powerKnown: false, displayActive: true)
        #expect(online.virtualDisplayState == .online && online.isProtectedAgainstClamshellDropout)
    }

    @Test func unavailableLockReadingCannotConfirmOrRefreshAPreviousLock() {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample())
        #expect(status.beginLock() == true)
        status.receive(sample(1, locked: true, lockKnown: false))
        #expect(status.lock == .pending && status.lastReport?.wasLocked == nil)
        status.receive(sample(2, locked: true))
        #expect(status.lock == .confirmed && status.lastReport?.wasLocked == true)
        status.receive(sample(3, locked: true, lockKnown: false))
        #expect(status.lock == .idle && status.lastReport?.wasLocked == nil)
        status.disconnect()
        #expect(status.lastReport?.wasLocked == nil && status.lastReport?.deviceID == mac)
    }

    @Test func explicitLockWhileUnknownRemainsUnconfirmedAfterTimeout() {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(locked: true, lockKnown: false))
        #expect(status.beginLock() == true)
        status.receive(sample(1, lockKnown: false))
        #expect(status.lock == .pending)
        #expect(status.beginLock() == false)
        status.endPendingLock()
        #expect(status.lock == .unknown)
        status.disconnect()
        #expect(status.lock == .unknown && status.lastReport?.wasLocked == nil)
    }
}
