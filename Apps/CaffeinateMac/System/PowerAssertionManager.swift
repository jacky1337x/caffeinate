import Foundation
import CaffeinateCore
import IOKit.pwr_mgt
import Observation

/// Compute all requests from one sample. Display connectivity is deliberately not a
/// trigger: an AC-powered dock may lose both video links while remaining attached.
struct PowerPolicy: Equatable {
    let preventIdle: Bool
    let keepDisplayOn: Bool
    let preventSystem: Bool
    let mountVirtual: Bool
    let disableSleep: Bool

    init(mode: AwakeMode, strategy: ClamshellStrategy, keepDisplayAwake: Bool,
         autoRevertOnBattery: Bool, onAC: Bool, locked: Bool, preparingLock: Bool) {
        preventIdle = mode != .off
        keepDisplayOn = preventIdle && keepDisplayAwake
        preventSystem = preventIdle && onAC
        // A preference for keeping virtual displays on battery never permits
        // a machine-wide sleep override without confirmed external power.
        let shield = mode == .clamshellShield && (onAC || (!autoRevertOnBattery && !strategy.usesSystemDisableSleep))
        mountVirtual = shield && strategy.usesVirtualDisplay &&
            (strategy == .virtualDisplayAlways || locked || preparingLock)
        disableSleep = shield && onAC && strategy.usesSystemDisableSleep
    }
}

@MainActor
@Observable
final class PowerAssertionManager {
    private let acquire: (String, String) -> IOPMAssertionID?
    private let release: (IOPMAssertionID) -> Void
    private var display: IOPMAssertionID?
    private var idle: IOPMAssertionID?
    private var system: IOPMAssertionID?

    var isDisplayAssertionActive: Bool { display != nil }
    var isIdleAssertionActive: Bool { idle != nil }
    var isSystemAssertionActive: Bool { system != nil }

    init(acquire: @escaping (String, String) -> IOPMAssertionID? = { type, reason in
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id
        )
        return result == kIOReturnSuccess ? id : nil
    }, release: @escaping (IOPMAssertionID) -> Void = { _ = IOPMAssertionRelease($0) }) {
        self.acquire = acquire
        self.release = release
    }

    func apply(_ policy: PowerPolicy) {
        idle = update(idle, needed: policy.preventIdle, type: kIOPMAssertionTypePreventUserIdleSystemSleep,
                      reason: "Caffeinate: Prevent system idle sleep")
        display = update(display, needed: policy.keepDisplayOn, type: kIOPMAssertionTypePreventUserIdleDisplaySleep,
                         reason: "Caffeinate: Prevent display idle sleep")
        system = update(system, needed: policy.preventSystem, type: "PreventSystemSleep",
                        reason: "Caffeinate: Prevent AC system sleep")
    }

    private func update(_ id: IOPMAssertionID?, needed: Bool, type: String, reason: String) -> IOPMAssertionID? {
        if needed { return id ?? acquire(type, reason) }
        if let id { release(id) }
        return nil
    }

    func releaseAll() {
        for id in [display, idle, system].compactMap({ $0 }) { release(id) }
        display = nil
        idle = nil
        system = nil
    }
}
