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

/// The only writer of the system-wide setting. Serialize admin prompts, including
/// compensating changes when an earlier prompt completes after an unplug or quit.
@MainActor
@Observable
final class SystemSleepController {
    private let defaults: UserDefaults
    private static let ownershipKey = "caffeinate.sleepDisabledByApp"
    // Existing boolean markers read as 0 or 1. A single stored value keeps
    // ownership and the pending readback together if the app quits mid-write.
    private enum Recovery: Int {
        case clear = 0
        case owned = 1
        case pendingEnable = 2
    }

    private var recovery: Recovery
    private let read: () -> Bool?
    private let write: @MainActor (Bool) async throws -> Void
    private let writeSynchronously: (Bool) throws -> Void
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var writing = false
    @ObservationIgnored var onChange: (() -> Void)?
    private var desired: Bool?
    private(set) var isBusy = false
    private(set) var error: String?
    var didEnableSleepDisabledByApp: Bool { recovery != .clear }

    init(defaults: UserDefaults = .standard,
         read: @escaping () -> Bool? = SystemSleepController.readSystemSleepDisabled,
         writeSynchronously: @escaping (Bool) throws -> Void = SystemSleepController.runCommand,
         write: @escaping @MainActor (Bool) async throws -> Void = { disabled in
             try await Task.detached { try SystemSleepController.runCommand(disabled) }.value
         }) {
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
        guard recovery != state else { return }
        defaults.set(state.rawValue, forKey: Self.ownershipKey)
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
            if desired == true { error = nil }
        }
        // The original false value can be stale until the enable is seen or
        // an explicit restore completes, even across a relaunch.
        guard !disabled, recovery == .owned else { return }
        record(.clear)
        error = desired == true ? SystemSleepControlError.notConfirmed.localizedDescription : nil
    }

    func request(_ disabled: Bool, retry: Bool = false) {
        guard retry || desired != disabled else { return }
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
        while let target = desired {
            if !target && !didEnableSleepDisabledByApp { return }
            let original = read()
            if original == true && recovery == .pendingEnable { record(.owned) }
            if original == target && recovery != .pendingEnable {
                if !target { record(.clear) }
                return
            }
            if target && original == nil {
                error = SystemSleepControlError.unknownState.localizedDescription
                return
            }
            let previousPending = recovery == .pendingEnable
            if target { record(.pendingEnable) }
            do {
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
                if target && desired == false { continue }
                guard observed == target else { throw SystemSleepControlError.notConfirmed }
                if !target { record(.clear) }
            } catch {
                let writeFailed = writing
                writing = false
                if target && writeFailed && !previousPending {
                    // A failed launch or explicit cancellation predates execution.
                    // Do not claim a concurrent change made by another tool.
                    switch error as? SystemSleepControlError {
                    case .authorizationCancelled, .launchFailed: record(.clear)
                    default: if read() == false { record(.clear) }
                    }
                }
                if !target && recovery == .owned && read() == false {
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
        if writing {
            desired = false
            return
        }
        desired = nil
        guard didEnableSleepDisabledByApp else { return }
        do {
            if recovery == .pendingEnable || read() != false {
                try writeSynchronously(false)
                guard read() == false else { throw SystemSleepControlError.notConfirmed }
            }
            record(.clear)
            error = nil
        } catch {
            if recovery == .owned && read() == false {
                record(.clear)
                self.error = nil
                return
            }
            report(error)
            NSLog("Caffeinate: system sleep recovery pending")
        }
    }

    private nonisolated static func runCommand(_ disabled: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let value = disabled ? "1" : "0"
        process.arguments = ["-e", "do shell script \"/usr/bin/pmset -a disablesleep \(value)\" with administrator privileges"]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do { try process.run() } catch { throw SystemSleepControlError.launchFailed }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            // osascript appends the Apple event error number to its localized text.
            let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if result.hasSuffix("(-128)") { throw SystemSleepControlError.authorizationCancelled }
            throw SystemSleepControlError.executionFailed("osascript")
        }
    }
}
