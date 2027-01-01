import Foundation
import IOKit
import Observation

enum SystemSleepControlError: LocalizedError {
    case unknownState
    case notConfirmed
    case authorizationCancelled
    case launchFailed
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownState: String(localized: "Couldn’t read the original sleep setting. Sleep settings were left unchanged.")
        case .notConfirmed: String(localized: "Couldn’t verify the change. Check your Mac’s power settings.")
        case .authorizationCancelled: String(localized: "Administrator authorization was cancelled.")
        case .launchFailed, .executionFailed: String(localized: "The administrator action failed. Check your Mac’s power settings and try again.")
        }
    }
}

/// Serialize administrator requests and retain ownership until restoration
/// is verified. New sessions delegate the actual write to SystemSleepGuard.
@MainActor
@Observable
final class SystemSleepController {
    private let defaults: UserDefaults
    private static let ownershipKey = "caffeinate.sleepDisabledByApp"
    // A UUID names the independent guard's journal. Integers and older
    // boolean markers are still understood when recovering a prior version.
    private enum Recovery: Int {
        case clear = 0
        case owned = 1
        case pendingEnable = 2
    }

    @ObservationIgnored private var liveGuard: SystemSleepGuard?
    private var recovery: Recovery
    private let read: () -> Bool?
    private let write: @MainActor (Bool) async throws -> Void
    private let writeSynchronously: @MainActor (Bool) throws -> Void
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var writing = false
    @ObservationIgnored var onChange: (() -> Void)?
    private var desired: Bool?
    private(set) var isBusy = false
    private(set) var error: String?
    var didEnableSleepDisabledByApp: Bool { recovery != .clear }

    convenience init(defaults: UserDefaults = .standard) {
        let previous = defaults.string(forKey: Self.ownershipKey).flatMap(UUID.init(uuidString:))
        let supervisor = SystemSleepGuard(previous: previous)
        self.init(defaults: defaults, read: SystemSleepController.readSystemSleepDisabled,
                  writeSynchronously: { _ in try supervisor.restoreSynchronously() },
                  write: { disabled in
                      if disabled { try await supervisor.enable() }
                      else { try await supervisor.restore() }
                  })
        liveGuard = supervisor
        if previous != nil {
            if supervisor.hasJournal {
                recovery = .pendingEnable
            } else {
                // An unapproved request or a verified independent recovery.
                // A subsequent change by a different application isn't ours.
                defaults.removeObject(forKey: Self.ownershipKey)
                supervisor.clear()
                recovery = .clear
            }
        }
        supervisor.ended = { [weak self] in
            guard let self, !isBusy, didEnableSleepDisabledByApp else { return }
            if liveGuard?.hasJournal == true {
                // Latch the interrupted session in AppState before requesting
                // recovery. Power updates must not restart the old strategy.
                report(SystemSleepControlError.notConfirmed)
                onChange?()
                request(false)
            } else {
                record(.clear)
                if desired == true { error = SystemSleepControlError.notConfirmed.localizedDescription }
                onChange?()
            }
        }
    }

    init(defaults: UserDefaults,
         read: @escaping () -> Bool?,
         writeSynchronously: @escaping @MainActor (Bool) throws -> Void,
         write: @escaping @MainActor (Bool) async throws -> Void) {
        self.defaults = defaults
        self.read = read
        self.write = write
        self.writeSynchronously = writeSynchronously
        recovery = Recovery(rawValue: defaults.integer(forKey: Self.ownershipKey)) ?? .clear
    }

    nonisolated static func readSystemSleepDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(
            service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        return (value as? NSNumber)?.boolValue
    }

    private func record(_ state: Recovery) {
        if state == .clear { liveGuard?.clear() }
        if let id = liveGuard?.id {
            defaults.set(id.uuidString, forKey: Self.ownershipKey)
        } else {
            defaults.set(state.rawValue, forKey: Self.ownershipKey)
        }
        recovery = state
    }

    private func report(_ failure: any Error) {
        // Process errors may contain local paths and raw administrator output.
        let cause = (failure as? SystemSleepControlError) ?? .executionFailed("process")
        error = didEnableSleepDisabledByApp
            ? String(localized: "Sleep setting unconfirmed. \(cause.localizedDescription)")
            : cause.localizedDescription
    }

    /// Once a fresh sample confirms the setting has been restored, a subsequent
    /// change by another tool no longer belongs to us. Ignore samples taken
    /// during authorization, when the old value may still be visible.
    func observeSystemSleepDisabled(_ disabled: Bool?) {
        // The initial sample precedes bootstrap reconciliation. Leave that
        // recovery check to the regular worker so it reports completion.
        guard desired != nil, !isBusy, didEnableSleepDisabledByApp, let disabled else { return }
        if disabled && recovery == .pendingEnable {
            record(.owned)
            if desired == true && liveGuard?.mustRestoreFirst != true { error = nil }
        }
        // The original false value can be stale until the enable is seen or
        // an explicit restore completes, even across a relaunch.
        guard !disabled, recovery == .owned else { return }
        // The independent observer will finish its own readback and retire
        // the journal. Don't toggle the desired policy on an external change.
        if liveGuard?.hasJournal == true { return }
        record(.clear)
        error = desired == true ? SystemSleepControlError.notConfirmed.localizedDescription : nil
    }

    func request(_ disabled: Bool, retry: Bool = false) {
        guard retry || desired != disabled else { return }
        if !disabled { liveGuard?.withdraw() }
        desired = disabled
        error = nil
        guard worker == nil, disabled || didEnableSleepDisabledByApp else { return }
        isBusy = true
        worker = Task { [weak self] in await self?.drain() }
    }

    func waitUntilSettled() async {
        while let worker { await worker.value }
    }

    private func drain() async {
        defer {
            worker = nil
            isBusy = false
            onChange?()
        }
        while let requested = desired {
            // A quick reconnect must not cancel a pending rollback. Complete
            // the old lease first, even if its previous value is still visible.
            let target = requested && liveGuard?.mustRestoreFirst != true
            if !target && !didEnableSleepDisabledByApp { return }
            let original = read()
            if original == true && recovery == .pendingEnable { record(.owned) }
            if original == target && recovery != .pendingEnable && (target || liveGuard?.id == nil) {
                if !target { record(.clear) }
                return
            }
            if target && original == nil {
                error = SystemSleepControlError.unknownState.localizedDescription
                return
            }
            let previousPending = recovery == .pendingEnable
            do {
                if target {
                    try liveGuard?.prepare()
                    record(.pendingEnable)
                    // The independent guard must have a durable recovery ID
                    // before it can make any system-wide change.
                    if liveGuard != nil && !defaults.synchronize() {
                        record(.clear)
                        throw SystemSleepControlError.launchFailed
                    }
                }
                writing = true
                try await write(target)
                writing = false
                // Once an inverse command has completed, even a delayed false
                // readback can retire the marker for a previously unseen enable.
                if !target { record(.owned) }
                var observed = read()
                for _ in 0..<3 {
                    // A pending restore must be verified before re-enabling.
                    // A pending enable can yield immediately to a restore.
                    guard observed != target, !target || desired == true else { break }
                    try await Task.sleep(for: .milliseconds(100))
                    guard desired != nil else { return } // synchronous shutdown took over
                    observed = read()
                }
                if target && observed == true { record(.owned) }
                if target && (desired == false || liveGuard?.mustRestoreFirst == true) { continue }
                guard observed == target else { throw SystemSleepControlError.notConfirmed }
                if !target { record(.clear) }
            } catch {
                let writeFailed = writing
                writing = false
                if target { liveGuard?.withdraw() }
                if target && writeFailed && !previousPending {
                    // A failed launch or explicit cancellation predates execution.
                    // Do not claim a concurrent change made by another tool.
                    switch error as? SystemSleepControlError {
                    case .authorizationCancelled, .launchFailed: record(.clear)
                    default:
                        // An ambiguous failure can follow a successful write.
                        // Never discard pending ownership on one stale sample.
                        if let liveGuard, !liveGuard.hasJournal { record(.clear) }
                    }
                }
                if !target && recovery == .owned && liveGuard?.hasJournal != true && read() == false {
                    record(.clear)
                    if desired == true { continue }
                    return
                }
                if !target || target == desired {
                    report(error)
                    return
                }
            }
            if desired == target { return }
        }
    }

    /// Last resort if termination bypasses the asynchronous termination delegate.
    func revertSynchronouslyIfOwned() {
        // A task queued on the main actor may not have recorded ownership yet.
        // Drop queued work and let an in-flight prompt serialize its own undo.
        liveGuard?.withdraw()
        if writing {
            desired = false
            return
        }
        desired = nil
        guard didEnableSleepDisabledByApp else { return }
        do {
            if recovery == .pendingEnable || liveGuard?.hasJournal == true || read() != false {
                try writeSynchronously(false)
                guard read() == false else { throw SystemSleepControlError.notConfirmed }
            }
            record(.clear)
            error = nil
        } catch {
            if recovery == .owned && liveGuard?.hasJournal != true && read() == false {
                record(.clear)
                self.error = nil
                return
            }
            report(error)
            NSLog("Caffeinate: system sleep recovery pending")
        }
    }
}
