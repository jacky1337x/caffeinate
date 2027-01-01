import Foundation

// MARK: - Awake Modes & Clamshell Protection

/// Active keep-awake operating mode on macOS.
public enum AwakeMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// No keep-awake assertions active; macOS uses default power settings.
    case off
    /// Prevent idle sleep. The display can sleep independently.
    case standard
    /// Standard assertions plus Clamshell Sleep protection to survive transient
    /// external display disconnects while the MacBook lid is closed.
    case clamshellShield

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off:
            return String(localized: "Off", bundle: .module)
        case .standard:
            return String(localized: "Keep Awake", bundle: .module)
        case .clamshellShield:
            return String(localized: "Clamshell Shield", bundle: .module)
        }
    }

    public var shortDescription: String {
        switch self {
        case .off:
            return String(localized: "Use the default macOS sleep settings.", bundle: .module)
        case .standard:
            return String(localized: "Keep your Mac awake and choose whether the display stays on.", bundle: .module)
        case .clamshellShield:
            return String(localized: "Keep your Mac awake with extra protection when the lid is closed.", bundle: .module)
        }
    }
}

/// Strategy used by `.clamshellShield` to prevent `Clamshell Sleep` when external displays drop.
public enum ClamshellStrategy: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Spins up a lightweight `CGVirtualDisplay` only while the Mac screen is locked.
    /// Zero desktop cursor interference while working, no admin password required.
    case virtualDisplayOnLock
    /// Keeps a lightweight `CGVirtualDisplay` active continuously while shield is enabled.
    /// Protects against display glitches even while unlocked, no admin password required.
    case virtualDisplayAlways
    /// Uses `pmset -a disablesleep 1` (requires administrator authorization).
    /// Automatically reverts on battery switch (when enabled) and app exit.
    case systemDisableSleep
    /// Combines lock-screen virtual display keep-alive with system `disablesleep`.
    case hybrid

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .virtualDisplayOnLock:
            return String(localized: "On Lock (Recommended)", bundle: .module)
        case .virtualDisplayAlways:
            return String(localized: "Always On", bundle: .module)
        case .systemDisableSleep:
            return String(localized: "Disable Sleep (pmset)", bundle: .module)
        case .hybrid:
            return String(localized: "Combined", bundle: .module)
        }
    }

    public var detailDescription: String {
        switch self {
        case .virtualDisplayOnLock:
            return String(localized: "Connect a virtual display when the screen locks and remove it on unlock. No administrator access is needed.", bundle: .module)
        case .virtualDisplayAlways:
            return String(localized: "Keep a virtual display connected even when unlocked to help during display dropouts. No administrator access is needed.", bundle: .module)
        case .systemDisableSleep:
            return String(localized: "Use pmset to disable sleep system-wide. Requires administrator approval. Caffeinate can restore sleep on battery and when it quits.", bundle: .module)
        case .hybrid:
            return String(localized: "Connect a virtual display on lock and disable system sleep. Disabling sleep requires administrator approval.", bundle: .module)
        }
    }

    public var usesVirtualDisplay: Bool {
        switch self {
        case .virtualDisplayOnLock, .virtualDisplayAlways, .hybrid:
            return true
        case .systemDisableSleep:
            return false
        }
    }

    public var usesSystemDisableSleep: Bool {
        switch self {
        case .systemDisableSleep, .hybrid:
            return true
        case .virtualDisplayOnLock, .virtualDisplayAlways:
            return false
        }
    }
}

/// Optional timer for an active keep-awake session.
public enum AwakeDuration: Codable, Equatable, Hashable, Sendable {
    case indefinite
    case minutes(Int)

    public var displayName: String {
        switch self {
        case .indefinite:
            return String(localized: "No Timer", bundle: .module)
        case .minutes(let mins):
            if mins >= 60 && mins % 60 == 0 {
                return String(localized: "\(String(mins / 60)) hr", bundle: .module)
            }
            return String(localized: "\(String(mins)) min", bundle: .module)
        }
    }

    public var timeInterval: TimeInterval? {
        switch self {
        case .indefinite:
            return nil
        case .minutes(let mins):
            return TimeInterval(max(1, mins) * 60)
        }
    }

    public static let presets: [AwakeDuration] = [
        .indefinite,
        .minutes(30),
        .minutes(60),
        .minutes(120),
        .minutes(240),
        .minutes(480)
    ]
}

// MARK: - Telemetry Models

/// Snapshot of a connected macOS display.
public struct DisplayInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let isBuiltin: Bool
    public let isMain: Bool
    public let isVirtual: Bool

    public init(
        id: UInt32,
        name: String,
        width: Int,
        height: Int,
        isBuiltin: Bool,
        isMain: Bool,
        isVirtual: Bool
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.isBuiltin = isBuiltin
        self.isMain = isMain
        self.isVirtual = isVirtual
    }

    public var displayName: String {
        if isVirtual { return String(localized: "Caffeinate Virtual Display", bundle: .module) }
        if isBuiltin { return String(localized: "Built-in Display", bundle: .module) }
        if name.isEmpty || name == "#\(id)" { return String(localized: "External Display #\(String(id))", bundle: .module) }
        return name
    }

    public var resolutionText: String {
        "\(width)×\(height)"
    }
}

public enum DisplayEventKind: String, Codable, Sendable {
    case displayConnected
    case displayDisconnected
    case displayReconfigured
    case virtualDisplayMounted
    case virtualDisplayUnmounted
    case clamshellClosed
    case clamshellOpened
    case powerSwitchedToAC
    case powerSwitchedToBattery
    case screenLocked
    case screenUnlocked
    case sleepDisabledChanged
    case safetyRevertTriggered
    case remoteCommandExecuted
}

/// Timestamped power/display diagnostic event captured by the macOS agent.
public struct DisplayEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let kind: DisplayEventKind
    public let title: String
    public let detail: String
    public let context: Context?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: DisplayEventKind,
        title: String,
        detail: String,
        context: Context? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.title = title
        self.detail = detail
        self.context = context
    }
}

/// Derived from confirmed resources as well as the selected policy. Only the
/// underlying optional facts cross the wire, keeping older peers compatible.
public enum VirtualDisplayState: String, Encodable, Sendable {
    case off, standby, connecting, online, onlyDisplay, paused, failed, disconnected, unknown

    public init(mode: AwakeMode, strategy: ClamshellStrategy, onAC: Bool?, revertOnBattery: Bool,
                locked: Bool?, active: Bool, connecting: Bool, failed: Bool, displays: [DisplayInfo]?) {
        if active {
            self = displays?.count == 1 && displays?.first?.isVirtual == true ? .onlyDisplay : .online
        } else if mode != .clamshellShield || !strategy.usesVirtualDisplay {
            self = .off
        } else if onAC == false && revertOnBattery {
            self = .paused
        } else if failed {
            self = .failed
        } else if connecting {
            self = .connecting
        } else if (onAC == nil && revertOnBattery) || (strategy != .virtualDisplayAlways && locked == nil) {
            self = .unknown
        } else if strategy != .virtualDisplayAlways && locked == false {
            self = .standby
        } else {
            self = .disconnected
        }
    }

    public var displayName: String {
        switch self {
        case .off: String(localized: "Virtual display off", bundle: .module)
        case .standby: String(localized: "Connects on lock", bundle: .module)
        case .connecting: String(localized: "Connecting virtual display…", bundle: .module)
        case .online: String(localized: "Virtual display connected", bundle: .module)
        case .onlyDisplay: String(localized: "Only virtual display online", bundle: .module)
        case .paused: String(localized: "Paused on battery", bundle: .module)
        case .failed: String(localized: "Virtual display failed", bundle: .module)
        case .disconnected: String(localized: "Virtual display disconnected", bundle: .module)
        case .unknown: String(localized: "Unknown value", bundle: .module)
        }
    }
}

/// A saved workspace display. The profile ID outlives its temporary CoreGraphics
/// display ID. Dimensions are the target output pixels after rotation.
public struct WorkDisplayStatus: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case saved, connecting, online, failed
    }

    public let id: UUID
    public let name: String
    public let width: Int
    public let height: Int
    public let refreshRate: Int
    public let hiDPI: Bool
    public let state: State
    public let displayID: UInt32?
    public let canMount: Bool
    public let canUnmount: Bool

    public init(id: UUID, name: String, width: Int, height: Int, refreshRate: Int, hiDPI: Bool,
                state: State, displayID: UInt32?, canMount: Bool, canUnmount: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.state = state
        self.displayID = state == .online ? displayID : nil
        self.canMount = canMount
        self.canUnmount = canUnmount
    }
}

/// Complete real-time telemetry snapshot pushed from macOS to paired iOS clients.
public struct MacPowerSnapshot: Codable, Equatable, Sendable {
    public let deviceId: UUID
    public let hostName: String
    public let modelIdentifier: String
    public let osVersion: String
    public let timestamp: Date

    // Awake & Shield State
    public let awakeMode: AwakeMode
    public let clamshellStrategy: ClamshellStrategy
    public let displayAssertionActive: Bool
    public let idleAssertionActive: Bool
    public let virtualDisplayActive: Bool
    public let virtualDisplayConnecting: Bool?
    public let virtualDisplayFailed: Bool?
    /// False means enumeration failed, so an empty list is not evidence of a dropout.
    public let displayListKnown: Bool?
    public let systemSleepDisabled: Bool
    /// Absent on older hosts, which did not distinguish a failed read from false.
    public let systemSleepStateKnown: Bool?
    public let expiresAt: Date?

    // Lock & Activity State
    public let isScreenLocked: Bool
    /// Older peers omit validity flags. Only an explicit false invalidates a reading.
    public let lockStateKnown: Bool?
    public let lockedSince: Date?
    public let idleSeconds: Double

    // Hardware & Power State
    public let isClamshellClosed: Bool
    public let lidStateKnown: Bool?
    public let isOnACPower: Bool
    public let powerSourceKnown: Bool?
    public let batteryPercent: Int?
    public let isCharging: Bool
    public let autoRevertOnBattery: Bool

    // Displays & Diagnostics
    public let displays: [DisplayInfo]
    public let recentEvents: [DisplayEvent]
    public let displayDropoutCount: Int

    // Remote Clients
    public let connectedClientsCount: Int
    public let pairedClientsCount: Int

    /// Only hosts supplying both fields support work-display control. A missing
    /// list signals an older host, while an empty list means no saved profiles.
    public let workDisplays: [WorkDisplayStatus]?
    public let workDisplayRevision: UUID?

    /// Omitted by older hosts and when monitoring sharing is disabled.
    public let monitoring: MonitoringSummary?

    public init(
        deviceId: UUID,
        hostName: String,
        modelIdentifier: String,
        osVersion: String,
        timestamp: Date = Date(),
        awakeMode: AwakeMode,
        clamshellStrategy: ClamshellStrategy,
        displayAssertionActive: Bool,
        idleAssertionActive: Bool,
        virtualDisplayActive: Bool,
        virtualDisplayConnecting: Bool? = nil,
        virtualDisplayFailed: Bool? = nil,
        displayListKnown: Bool? = nil,
        systemSleepDisabled: Bool,
        systemSleepStateKnown: Bool? = nil,
        expiresAt: Date?,
        isScreenLocked: Bool,
        lockedSince: Date?,
        idleSeconds: Double,
        isClamshellClosed: Bool,
        isOnACPower: Bool,
        batteryPercent: Int?,
        isCharging: Bool,
        autoRevertOnBattery: Bool,
        displays: [DisplayInfo],
        recentEvents: [DisplayEvent],
        displayDropoutCount: Int,
        connectedClientsCount: Int,
        pairedClientsCount: Int,
        workDisplays: [WorkDisplayStatus]? = nil,
        workDisplayRevision: UUID? = nil,
        monitoring: MonitoringSummary? = nil,
        lockStateKnown: Bool? = nil,
        lidStateKnown: Bool? = nil,
        powerSourceKnown: Bool? = nil
    ) {
        self.deviceId = deviceId
        self.hostName = hostName
        self.modelIdentifier = modelIdentifier
        self.osVersion = osVersion
        self.timestamp = timestamp
        self.awakeMode = awakeMode
        self.clamshellStrategy = clamshellStrategy
        self.displayAssertionActive = displayAssertionActive
        self.idleAssertionActive = idleAssertionActive
        self.virtualDisplayActive = virtualDisplayActive
        self.virtualDisplayConnecting = virtualDisplayConnecting
        self.virtualDisplayFailed = virtualDisplayFailed
        self.displayListKnown = displayListKnown
        self.systemSleepDisabled = systemSleepDisabled
        self.systemSleepStateKnown = systemSleepStateKnown
        self.expiresAt = expiresAt
        self.isScreenLocked = isScreenLocked
        self.lockStateKnown = lockStateKnown
        self.lockedSince = lockedSince
        self.idleSeconds = idleSeconds
        self.isClamshellClosed = isClamshellClosed
        self.lidStateKnown = lidStateKnown
        self.isOnACPower = isOnACPower
        self.powerSourceKnown = powerSourceKnown
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.autoRevertOnBattery = autoRevertOnBattery
        self.displays = displays
        self.recentEvents = recentEvents
        self.displayDropoutCount = displayDropoutCount
        self.connectedClientsCount = connectedClientsCount
        self.pairedClientsCount = pairedClientsCount
        self.workDisplays = workDisplays
        self.workDisplayRevision = workDisplayRevision
        self.monitoring = monitoring
    }

    /// Physical external displays (excluding built-in panel and our own virtual display).
    public var physicalExternalDisplays: [DisplayInfo] {
        displays.filter { !$0.isBuiltin && !$0.isVirtual }
    }

    public var observedScreenLocked: Bool? { lockStateKnown == false ? nil : isScreenLocked }
    public var observedLidClosed: Bool? { lidStateKnown == false ? nil : isClamshellClosed }
    public var observedACPower: Bool? { powerSourceKnown == false ? nil : isOnACPower }

    public var virtualDisplayState: VirtualDisplayState {
        VirtualDisplayState(mode: awakeMode, strategy: clamshellStrategy, onAC: observedACPower,
                            revertOnBattery: autoRevertOnBattery, locked: observedScreenLocked,
                            active: virtualDisplayActive, connecting: virtualDisplayConnecting == true,
                            failed: virtualDisplayFailed == true, displays: displayListKnown == false ? nil : displays)
    }

    public var virtualDisplayStatusText: String { virtualDisplayState.displayName }

    /// Reports observed resources, never a selected strategy or a guarantee of sleep prevention.
    public var isProtectedAgainstClamshellDropout: Bool {
        observedLidClosed == false || virtualDisplayActive || (systemSleepStateKnown != false && systemSleepDisabled)
    }
}
