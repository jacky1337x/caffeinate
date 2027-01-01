import AppKit
import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import CaffeinateCore

/// Snapshot of raw macOS hardware, lock screen, power, and display state.
struct SystemTelemetry: Equatable, Sendable {
    var isScreenLocked: Bool = false
    var lockedSince: Date? = nil
    var idleSeconds: Double = 0
    var isClamshellClosed: Bool = false
    var systemSleepDisabled: Bool?
    var isOnACPower: Bool = false
    var batteryPercent: Int? = nil
    var isCharging: Bool = false
    var displays: [DisplayInfo] = []
    var displayFrames: [UInt32: CGRect] = [:]
    var displayListKnown = true
    var powerSourceKnown = true
    var lockStateKnown = true
    var lidStateKnown = true

    var externalDisplays: [DisplayInfo]? {
        displayListKnown ? displays.filter { !$0.isBuiltin && !$0.isVirtual } : nil
    }
}

@MainActor
protocol TelemetryMonitoring: AnyObject {
    var onTelemetryChanged: ((SystemTelemetry) -> Void)? { get set }
    var onEvent: ((DisplayEvent) -> Void)? { get set }
    var virtualDisplayIDs: (() -> Set<CGDirectDisplayID>)? { get set }
    var displayDropoutCount: Int { get }
    func start()
    func refreshNow(force: Bool)
    func stop()
}

extension TelemetryMonitoring {
    func refreshNow() { refreshNow(force: false) }
}

/// Real-time macOS telemetry monitor combining:
/// - `DistributedNotificationCenter` (`com.apple.screenIsLocked` / `Unlocked`) + `CGSessionCopyCurrentDictionary`
/// - `IOPMrootDomain` (`AppleClamshellState`, `SleepDisabled`)
/// - `IOHIDSystem` (`HIDIdleTime`)
/// - `IOPS` power source notifications (instant AC <-> Battery transitions)
/// - `CGDisplayRegisterReconfigurationCallback` (live physical display connect/disconnect tracking)
@MainActor
final class SystemMonitor: TelemetryMonitoring {
    var onTelemetryChanged: ((SystemTelemetry) -> Void)?
    var onEvent: ((DisplayEvent) -> Void)?

    private(set) var telemetry = SystemTelemetry()
    private(set) var displayDropoutCount = 0

    var virtualDisplayIDs: (() -> Set<CGDirectDisplayID>)?

    private var pollTimer: Timer?
    private var powerRunLoopSource: CFRunLoopSource?
    private var previousExternal: [DisplayInfo]?
    private var isStarted = false
    private let sampleProvider: (() -> SystemTelemetry)?

    /// An injected source supplies complete samples without opening OS observers.
    init(sampleProvider: (() -> SystemTelemetry)? = nil) {
        self.sampleProvider = sampleProvider
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        // Initial synchronous read
        telemetry = sampleProvider?() ?? captureTelemetry()
        previousExternal = telemetry.externalDisplays
        if sampleProvider != nil {
            onTelemetryChanged?(telemetry)
            return
        }

        // Lock / Unlock distributed notifications
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )

        // Power source change RunLoop callback (AC <-> Battery)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<SystemMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                monitor.refreshNow()
            }
        }, selfPtr)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            self.powerRunLoopSource = source
        }

        // CoreGraphics display hotplug callback
        CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, selfPtr)

        // Lightweight periodic poll (2s) for HIDIdleTime, clamshell, SleepDisabled, battery %
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        onTelemetryChanged?(telemetry)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        guard sampleProvider == nil else { return }

        pollTimer?.invalidate()
        pollTimer = nil

        DistributedNotificationCenter.default().removeObserver(self)

        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            powerRunLoopSource = nil
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, selfPtr)
    }

    func refreshNow(force: Bool) {
        guard isStarted else { return }
        publish(sampleProvider?() ?? captureTelemetry(), force: force)
    }

    // Deliver a single, complete sample, including concurrent power and display changes.
    // Neither a lock notification nor a polling tick should bypass the other comparisons.
    private func publish(_ next: SystemTelemetry, force: Bool = false) {
        let old = telemetry
        telemetry = next

        let external = next.externalDisplays
        if next.lidStateKnown && old.isClamshellClosed != next.isClamshellClosed {
            onEvent?(DisplayEvent(next.isClamshellClosed ? .clamshellClosed : .clamshellOpened,
                                  context: .init(externalCount: external?.count)))
        }
        if next.powerSourceKnown && old.isOnACPower != next.isOnACPower {
            onEvent?(DisplayEvent(next.isOnACPower ? .powerSwitchedToAC : .powerSwitchedToBattery,
                                  context: .init(batteryPercent: next.batteryPercent)))
        }
        if next.lockStateKnown && old.isScreenLocked != next.isScreenLocked {
            onEvent?(DisplayEvent(next.isScreenLocked ? .screenLocked : .screenUnlocked))
        }
        if old.systemSleepDisabled != next.systemSleepDisabled {
            onEvent?(DisplayEvent(.sleepDisabledChanged, context: .init(sleepDisabled: next.systemSleepDisabled)))
        }

        // A failed CoreGraphics read is not a physical disconnect. Preserve the
        // last successful baseline without showing stale screens as online.
        if let external {
            if let previousExternal {
                let oldIDs = Set(previousExternal.map(\.id))
                let newIDs = Set(external.map(\.id))
                let removed = previousExternal.filter { !newIDs.contains($0.id) }
                let added = external.filter { !oldIDs.contains($0.id) }
                displayDropoutCount += removed.count
                for (kind, displays) in [(DisplayEventKind.displayDisconnected, removed), (.displayConnected, added)]
                    where !displays.isEmpty {
                    let names = displays.map(\.name).joined(separator: ", ")
                    onEvent?(DisplayEvent(kind, context: .init(externalCount: external.count, displayNames: names)))
                }
            }
            previousExternal = external
        }

        if force || old != next {
            onTelemetryChanged?(next)
        }
    }

    @objc private func handleScreenLocked() {
        guard isStarted else { return }
        var next = captureTelemetry()
        next.lockStateKnown = true
        next.isScreenLocked = true
        next.lockedSince = telemetry.lockedSince ?? next.lockedSince ?? Date()
        publish(next)
    }

    @objc private func handleScreenUnlocked() {
        guard isStarted else { return }
        var next = captureTelemetry()
        next.lockStateKnown = true
        next.isScreenLocked = false
        next.lockedSince = nil
        publish(next)
    }

    // MARK: - CoreGraphics Display Reconfiguration Callback

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        // Ignore beginConfigurationFlag; act once reconfiguration settles
        if flags.contains(.beginConfigurationFlag) { return }
        let monitor = Unmanaged<SystemMonitor>.fromOpaque(userInfo).takeUnretainedValue()
        Task { @MainActor in
            monitor.refreshNow()
        }
    }

    // MARK: - Low-Level Telemetry Readers

    private func captureTelemetry() -> SystemTelemetry {
        var snap = SystemTelemetry(lockStateKnown: false, lidStateKnown: false)
        snap.isScreenLocked = telemetry.isScreenLocked
        snap.lockedSince = telemetry.lockedSince

        // 1. Lock Screen state from CGSessionCopyCurrentDictionary
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
            let locked = (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
            snap.lockStateKnown = true
            snap.isScreenLocked = locked
            if !locked { snap.lockedSince = nil }
            if locked {
                if let ts = dict["CGSSessionScreenLockedTime"] as? TimeInterval, ts > 0 {
                    snap.lockedSince = Date(timeIntervalSince1970: ts)
                } else {
                    snap.lockedSince = telemetry.lockedSince ?? Date()
                }
            }
        }

        // 2. Clamshell & SleepDisabled from IOPMrootDomain
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if rootDomain != IO_OBJECT_NULL {
            defer { IOObjectRelease(rootDomain) }
            if let clamshell = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
                snap.lidStateKnown = true
                snap.isClamshellClosed = clamshell
            }
            snap.systemSleepDisabled = SystemSleepController.readSystemSleepDisabled()
        }

        // 3. HIDIdleTime from IOHIDSystem
        snap.idleSeconds = Self.readHIDIdleSeconds()

        // 4. Power source & battery from IOPS
        let power = Self.readPowerSourceInfo()
        snap.powerSourceKnown = power.isOnAC != nil
        snap.isOnACPower = power.isOnAC == true
        snap.batteryPercent = power.batteryPercent
        snap.isCharging = power.isCharging

        // 5. Connected displays (CGGetOnlineDisplayList + NSScreen names)
        if let displays = readOnlineDisplays() {
            snap.displays = displays
            snap.displayFrames = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, CGDisplayBounds($0.id)) })
        } else {
            snap.displayListKnown = false
        }
        return snap
    }

    private func readOnlineDisplays() -> [DisplayInfo]? {
        // Query into a single buffer. A full buffer could be truncated during
        // hot-plug, so grow it and retry instead of publishing a partial list.
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        while true {
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
            if count < ids.count { break }
            guard ids.count < 256 else { return nil }
            ids = [CGDirectDisplayID](repeating: 0, count: ids.count * 2)
        }

        var screenNamesByID: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                screenNamesByID[number.uint32Value] = screen.localizedName
            }
        }

        let owned = virtualDisplayIDs?() ?? []

        let online = ids.prefix(Int(count))
        guard !online.contains(kCGNullDirectDisplay), Set(online).count == online.count else { return nil }
        return online.map { did in
            let isBuiltin = CGDisplayIsBuiltin(did) != 0
            let isMain = CGDisplayIsMain(did) != 0
            let vendor = CGDisplayVendorNumber(did)
            let isVirtual = owned.contains(did) || vendor == 0xCAFE
            let name = screenNamesByID[did] ?? "#\(did)"
            return DisplayInfo(
                id: did,
                name: name,
                width: Int(CGDisplayPixelsWide(did)),
                height: Int(CGDisplayPixelsHigh(did)),
                isBuiltin: isBuiltin,
                isMain: isMain,
                isVirtual: isVirtual
            )
        }.sorted { lhs, rhs in
            if lhs.isVirtual != rhs.isVirtual { return !lhs.isVirtual }
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            return lhs.id < rhs.id
        }
    }

    private static func readHIDIdleSeconds() -> Double {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"), &iterator)
        guard kr == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iterator) }

        let entry = IOIteratorNext(iterator)
        guard entry != IO_OBJECT_NULL else { return 0 }
        defer { IOObjectRelease(entry) }

        guard let prop = IORegistryEntryCreateCFProperty(
            entry,
            "HIDIdleTime" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return 0
        }
        if let ns = prop as? NSNumber {
            return ns.doubleValue / 1_000_000_000.0
        }
        return 0
    }

    private static func readPowerSourceInfo() -> (isOnAC: Bool?, batteryPercent: Int?, isCharging: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (nil, nil, false)
        }

        let providing = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        let isOnAC = providing == kIOPSACPowerValue ? true : (providing == kIOPSBatteryPowerValue ? false : nil)

        var percent: Int?
        var charging = false
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let cur = desc[kIOPSCurrentCapacityKey] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
               maxCap > 0 {
                percent = Int((Double(cur) / Double(maxCap) * 100.0).rounded())
            }
            if let isChg = desc[kIOPSIsChargingKey] as? Bool {
                charging = isChg
            }
        }
        return (isOnAC, percent, charging)
    }
}

/// Hardware identification helpers for telemetry display.
enum MacHardwareInfo {
    static func hostName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    static func modelIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let bytes = model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func osVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
