import Foundation
import Testing

@MainActor
private final class SleepFixture {
    let domain = "caffeinate.sleep.test." + UUID().uuidString
    lazy var defaults = UserDefaults(suiteName: domain)!
    var reading: Bool? = false
    var writes: [Bool] = []
    var synchronousWrites: [Bool] = []
    var onEnable: (() -> Void)?
    var onRestore: (() -> Void)?
    var onReadback: (() -> Void)?
    var queuedReadings: [Bool?] = []
    var enableFailure: (any Error)?
    var delayReading = false
    var denyRestore = false

    private func read() -> Bool? {
        if !writes.isEmpty { onReadback?() }
        return queuedReadings.isEmpty ? reading : queuedReadings.removeFirst()
    }

    func controller() -> SystemSleepController {
        SystemSleepController(defaults: defaults, read: { [unowned self] in self.read() }, writeSynchronously: { [unowned self] target in
            self.synchronousWrites.append(target)
            if self.denyRestore { throw SystemSleepControlError.executionFailed("cancelled") }
            self.reading = target
        }, write: { [unowned self] target in
            self.writes.append(target)
            if target {
                self.onEnable?()
                if let enableFailure = self.enableFailure { throw enableFailure }
            } else {
                self.onRestore?()
                if self.denyRestore { throw SystemSleepControlError.executionFailed("cancelled") }
            }
            if !self.delayReading { self.reading = target }
        })
    }

    lazy var active = controller()

    func cleanup() {
        defaults.removePersistentDomain(forName: domain)
    }
}

@MainActor
struct SleepRecoveryTests {
    @Test func quitBeforeScheduledEnableCannotStartANewPrompt() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.active.request(true)
        rig.active.revertSynchronouslyIfOwned()
        await rig.active.waitUntilSettled()
        #expect(rig.writes.isEmpty && rig.synchronousWrites.isEmpty)
        #expect(!rig.active.didEnableSleepDisabledByApp)
    }

    @Test func quitWithQueuedRestorePerformsExactlyOneSynchronousUndo() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        rig.active.request(false)
        rig.active.revertSynchronouslyIfOwned()
        #expect(rig.synchronousWrites == [false])
        await rig.active.waitUntilSettled()
        #expect(rig.writes == [true])
        #expect(!rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func cancelledCompensationCannotBeHiddenByStaleReading() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.delayReading = true
        rig.denyRestore = true
        rig.onEnable = { [unowned rig] in
            rig.active.observeSystemSleepDisabled(false)
            rig.active.request(false)
        }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        rig.active.observeSystemSleepDisabled(false)
        #expect(rig.writes == [true, false])
        #expect(rig.active.error != nil && rig.controller().didEnableSleepDisabledByApp)

        rig.denyRestore = false
        rig.active.request(false, retry: true)
        await rig.active.waitUntilSettled()
        #expect(rig.writes == [true, false, false])
        #expect(rig.active.error == nil && !rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func observedRecoveryEndsOwnershipBeforeAnExternalEnable() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        rig.active.observeSystemSleepDisabled(nil)
        #expect(rig.active.didEnableSleepDisabledByApp)
        rig.reading = false
        rig.active.observeSystemSleepDisabled(rig.reading)
        #expect(!rig.controller().didEnableSleepDisabledByApp && rig.active.error != nil)
        rig.reading = true
        rig.active.observeSystemSleepDisabled(rig.reading)
        rig.active.request(false)
        await rig.active.waitUntilSettled()
        rig.active.revertSynchronouslyIfOwned()
        #expect(rig.reading == true && rig.writes == [true] && rig.synchronousWrites.isEmpty)
    }

    @Test func unverifiedTerminationRetainsRecoveryAcrossRelaunch() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        rig.denyRestore = true
        rig.reading = nil
        rig.active.revertSynchronouslyIfOwned()
        #expect(rig.active.error != nil && rig.active.didEnableSleepDisabledByApp)
        let restarted = rig.controller()
        #expect(restarted.didEnableSleepDisabledByApp)
        rig.denyRestore = false
        rig.reading = true
        restarted.request(false)
        await restarted.waitUntilSettled()
        #expect(rig.reading == false && rig.writes == [true, false])
        #expect(!rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func unconfirmedEnableSurvivesRelaunchWithStaleFalse() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.delayReading = true
        rig.denyRestore = true
        rig.onEnable = { [unowned rig] in rig.active.request(false) }
        rig.active.request(true)
        await rig.active.waitUntilSettled()

        let restarted = rig.controller()
        rig.denyRestore = false
        restarted.request(false)
        await restarted.waitUntilSettled()
        #expect(rig.reading == false)
        #expect(rig.writes == [true, false, false])
        #expect(!restarted.didEnableSleepDisabledByApp && !rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func confirmedLegacyMarkerWithRestoredSettingNeedsNoPrompt() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.defaults.set(true, forKey: "caffeinate.sleepDisabledByApp")
        #expect(rig.active.didEnableSleepDisabledByApp)
        rig.active.request(false)
        await rig.active.waitUntilSettled()
        #expect(rig.writes.isEmpty && !rig.controller().didEnableSleepDisabledByApp)
    }

    @Test(arguments: [SystemSleepControlError.authorizationCancelled, .launchFailed])
    func unexecutedRequestCannotClaimAnExternalChange(failure: SystemSleepControlError) async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.onEnable = { [unowned rig] in rig.reading = true }
        rig.enableFailure = failure
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        #expect(rig.active.error == failure.localizedDescription)
        #expect(!rig.controller().didEnableSleepDisabledByApp)
        rig.active.request(false)
        await rig.active.waitUntilSettled()
        #expect(rig.reading == true && rig.writes == [true])
    }

    @Test func lateRestoreReadbackPrecedesReenableAfterReplug() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        rig.onRestore = { [unowned rig] in
            rig.active.request(true)
            rig.queuedReadings = [true, true]
        }
        rig.active.request(false)
        await rig.active.waitUntilSettled()
        #expect(rig.writes == [true, false, true] && rig.reading == true)
        #expect(rig.active.error == nil && rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func synchronousQuitDuringReadbackTakesOverWithoutAnotherAsyncUndo() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.delayReading = true
        await withCheckedContinuation { waiting in
            rig.onReadback = { [unowned rig] in
                rig.onReadback = nil
                waiting.resume()
            }
            rig.active.request(true)
        }
        rig.active.revertSynchronouslyIfOwned()
        #expect(rig.synchronousWrites == [false])
        await rig.active.waitUntilSettled()
        #expect(rig.writes == [true] && !rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func delayedFalseCanVerifySubmittedRestoreAfterUnknownReadings() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.delayReading = true
        rig.onEnable = { [unowned rig] in
            rig.reading = nil
            rig.active.request(false)
        }
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        #expect(rig.writes == [true, false] && rig.active.error != nil)
        #expect(rig.controller().didEnableSleepDisabledByApp)
        rig.active.observeSystemSleepDisabled(false)
        #expect(rig.active.error == nil && !rig.controller().didEnableSleepDisabledByApp)
    }

    @Test func administratorOutputDoesNotReachTheInterface() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        let sentinel = "private-command-output"
        rig.enableFailure = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: sentinel])
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        #expect(rig.active.error?.contains(sentinel) == false)
        #expect(!SystemSleepControlError.executionFailed(sentinel).localizedDescription.contains(sentinel))
    }

    @Test func ambiguousEnableFailureCannotDiscardAnUnconfirmedChange() async {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        rig.enableFailure = SystemSleepControlError.executionFailed("interrupted")
        rig.active.request(true)
        await rig.active.waitUntilSettled()
        #expect(rig.active.error != nil && rig.active.didEnableSleepDisabledByApp)
        let restarted = rig.controller()
        rig.reading = true
        restarted.request(false)
        await restarted.waitUntilSettled()
        #expect(rig.writes == [true, false] && !restarted.didEnableSleepDisabledByApp)
    }

    @Test func completedGuardDoesNotReclaimAnotherToolsChangeAfterRestart() {
        let rig = SleepFixture()
        defer { rig.cleanup() }
        let key = "caffeinate.sleepDisabledByApp"
        // A missing privileged journal means either approval never happened
        // or the guard already confirmed the restore before the app returned.
        rig.defaults.set(UUID().uuidString, forKey: key)
        let restored = SystemSleepController(defaults: rig.defaults)
        #expect(!restored.didEnableSleepDisabledByApp && rig.defaults.object(forKey: key) == nil)
    }
}
