import CaffeinateCore
import Foundation
import Testing

/// The iPhone derives actions from authenticated reports. No app, keychain or
/// display server is involved in exercising its state transitions.
struct RemoteWorkDisplayTests {
    private let mac = UUID()
    private let profile = UUID()
    private let revision = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ state: WorkDisplayStatus.State = .saved, canMount: Bool = true, canUnmount: Bool = false,
                        supportsList: Bool = true, supportsRevision: Bool = true, changed: Bool = false,
                        at time: TimeInterval = 0) -> MacPowerSnapshot {
        let display = WorkDisplayStatus(id: profile, name: "Test", width: 1920, height: 1080, refreshRate: 60,
                                        hiDPI: false, state: state, displayID: state == .online ? 12 : nil,
                                        canMount: canMount, canUnmount: canUnmount)
        return MacPowerSnapshot(
            deviceId: mac, hostName: "Test", modelIdentifier: "Test", osVersion: "Test",
            timestamp: now.addingTimeInterval(time), awakeMode: .off, clamshellStrategy: .virtualDisplayOnLock,
            displayAssertionActive: false, idleAssertionActive: false, virtualDisplayActive: false,
            systemSleepDisabled: false, expiresAt: nil, isScreenLocked: false, lockedSince: nil,
            idleSeconds: 0, isClamshellClosed: true, isOnACPower: true, batteryPercent: nil, isCharging: false,
            autoRevertOnBattery: true, displays: [], recentEvents: [], displayDropoutCount: 0,
            connectedClientsCount: 1, pairedClientsCount: 1, workDisplays: supportsList ? [display] : nil,
            workDisplayRevision: supportsRevision ? (changed ? UUID() : revision) : nil
        )
    }

    @Test func diagnosticResultRequiresTheRequestedDisplayState() {
        let result = PhoneDiagnostics.Outcome.displayResult
        #expect(result(nil, true) == .unknown)
        #expect(result(sample(.connecting).workDisplays?.first, true) == .pending)
        #expect(result(sample(.failed).workDisplays?.first, true) == .failed)
        #expect(result(sample(.online).workDisplays?.first, true) == .succeeded)
        #expect(result(sample(.online).workDisplays?.first, false) == .unknown)
        #expect(result(sample(.saved).workDisplays?.first, true) == .unknown)
        #expect(result(sample(.saved).workDisplays?.first, false) == .succeeded)
    }

    @Test func requiresCapabilitiesAndCurrentPermission() throws {
        var status = RemoteStatus()
        status.connect(mac)
        for unavailable in [sample(supportsList: false), sample(supportsRevision: false, at: 1),
                            sample(canMount: false, at: 2), sample(.connecting, at: 3),
                            sample(.online, at: 4)] {
            status.receive(unavailable, now: now)
            #expect(status.displayRequest(for: profile, now: now) == nil)
        }
        status.receive(sample(.online, canMount: false, canUnmount: true, at: 5), now: now)
        let request = try #require(status.displayRequest(for: profile, now: now))
        #expect(request.target == mac && request.id == profile && request.revision == revision && !request.mounted)
        #expect(status.displayRequest(for: UUID(), now: now) == nil)
    }

    @Test func staleReportsAndRevisionsDoNotSend() throws {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(), now: now)
        let request = try #require(status.displayRequest(for: profile, now: now))
        #expect(request.mounted)
        status.receive(sample(at: -3), now: now.addingTimeInterval(14))
        #expect(status.beginDisplayRequest(request, now: now.addingTimeInterval(15)) == false)
        #expect(status.displayRequest(for: profile, now: now.addingTimeInterval(-1)) == nil)
        status.receive(sample(changed: true, at: 18), now: now.addingTimeInterval(18))
        #expect(status.beginDisplayRequest(request, now: now.addingTimeInterval(18)) == false)
        #expect(status.pendingDisplay == nil)
    }

    @Test func missingReplyNeedsExplicitRefreshAndAnOldTapCannotReplay() throws {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(), now: now)
        let request = try #require(status.displayRequest(for: profile, now: now))
        #expect(status.beginDisplayRequest(request, now: now) == true)
        #expect(status.pendingDisplay == profile)
        #expect(status.beginDisplayRequest(request, now: now) == false)
        status.disconnect()
        #expect(status.displayResultUnknown && status.pendingDisplay == nil)
        status.connect(mac)
        status.receive(sample(), now: now)
        #expect(status.displayRequest(for: profile, now: now) == nil)
        let started = status.beginRefresh()
        let refresh = try #require(started)
        status.receive(sample(), now: now)
        #expect(status.snapshot == nil)
        status.finishRefresh(refresh, with: sample(), now: now)
        #expect(!status.displayResultUnknown)
        #expect(status.beginDisplayRequest(request, now: now) == false)
        let fresh = try #require(status.displayRequest(for: profile, now: now))
        #expect(status.beginDisplayRequest(fresh, now: now) == true)
        status.endDisplayRequest()
        #expect(status.beginDisplayRequest(fresh, now: now) == false)
    }

    @Test func foregroundRefreshAndSwitchDiscardOldActions() throws {
        var status = RemoteStatus()
        status.connect(mac)
        status.receive(sample(), now: now)
        let request = try #require(status.displayRequest(for: profile, now: now))
        let started = status.beginRefresh()
        let refresh = try #require(started)
        status.finishRefresh(refresh, with: sample(), now: now)
        #expect(status.beginDisplayRequest(request, now: now) == false)
        let fresh = try #require(status.displayRequest(for: profile, now: now))
        #expect(status.beginDisplayRequest(fresh, now: now) == true)
        status.connect(UUID())
        status.receive(sample(), now: now)
        #expect(status.snapshot == nil && status.lastReport == nil && !status.displayResultUnknown)
        #expect(status.displayRequest(for: profile, now: now) == nil)
    }
}
