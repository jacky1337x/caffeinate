import Foundation

extension DisplayEvent {
    public enum VirtualDisplayFailure: String, Sendable {
        case offline, terminated, creationFailed, timedOut
    }

    /// Language-independent values for rendering events on another device.
    /// The original title and detail remain available to earlier clients.
    public struct Context: Codable, Equatable, Sendable {
        let externalCount: Int?
        let displayNames: String?
        let batteryPercent: Int?
        let sleepDisabled: Bool?
        let peerName: String?
        let fingerprint: String?
        let mode: AwakeMode?
        let failure: String?
        let retrying: Bool?

        public init(externalCount: Int? = nil, displayNames: String? = nil, batteryPercent: Int? = nil,
                    sleepDisabled: Bool? = nil, peerName: String? = nil, fingerprint: String? = nil,
                    mode: AwakeMode? = nil, failure: VirtualDisplayFailure? = nil, retrying: Bool? = nil) {
            self.externalCount = externalCount
            self.displayNames = displayNames
            self.batteryPercent = batteryPercent
            self.sleepDisabled = sleepDisabled
            self.peerName = peerName
            self.fingerprint = fingerprint
            self.mode = mode
            self.failure = failure?.rawValue
            self.retrying = retrying
        }
    }

    public init(_ kind: DisplayEventKind, context: Context = .init()) {
        let text = Self.describe(kind, context)
        self.init(kind: kind, title: text.title, detail: text.detail, context: context)
    }

    public var localizedText: (title: String, detail: String) {
        Self.describe(kind, context ?? Context())
    }

    private static func describe(_ kind: DisplayEventKind, _ context: Context) -> (title: String, detail: String) {
        let count = context.externalCount.map(String.init) ?? "—"
        switch kind {
        case .displayConnected:
            let detail = context.displayNames.map { String(localized: "\($0) connected · External displays: \(count)", bundle: .module) }
            return (String(localized: "External display connected", bundle: .module), detail ?? "")
        case .displayDisconnected:
            let detail = context.displayNames.map { String(localized: "\($0) disconnected · External displays: \(count)", bundle: .module) }
            return (String(localized: "External display disconnected", bundle: .module), detail ?? "")
        case .displayReconfigured:
            return (String(localized: "Display configuration changed", bundle: .module), "")
        case .virtualDisplayMounted:
            return (String(localized: "Virtual display connected", bundle: .module), "Caffeinate Keep-Alive")
        case .virtualDisplayUnmounted:
            let title: String
            switch context.failure.flatMap(VirtualDisplayFailure.init(rawValue:)) {
            case .offline: title = String(localized: "Virtual display offline", bundle: .module)
            case .terminated: title = String(localized: "Virtual display stopped unexpectedly", bundle: .module)
            case .creationFailed: title = String(localized: "Couldn’t create the virtual display", bundle: .module)
            case .timedOut: title = String(localized: "Virtual display didn’t come online", bundle: .module)
            case nil: return (String(localized: "Virtual display removed", bundle: .module), "Caffeinate Keep-Alive")
            }
            return (title, context.retrying == true ? String(localized: "Retrying soon", bundle: .module) : String(localized: "Virtual display unavailable. Check your display settings and try again.", bundle: .module))
        case .clamshellClosed:
            return (String(localized: "MacBook lid closed", bundle: .module), String(localized: "AppleClamshellState = Yes (external displays \(count))", bundle: .module))
        case .clamshellOpened:
            return (String(localized: "MacBook lid opened", bundle: .module), "AppleClamshellState = No")
        case .powerSwitchedToAC, .powerSwitchedToBattery:
            let title = kind == .powerSwitchedToAC ? String(localized: "Connected to power", bundle: .module) : String(localized: "Switched to battery", bundle: .module)
            let pct = context.batteryPercent.map { "\($0)%" } ?? String(localized: "Unknown value", bundle: .module)
            return (title, String(localized: "Battery level \(pct)", bundle: .module))
        case .screenLocked:
            return (String(localized: "Screen locked", bundle: .module), String(localized: "Lock screen active", bundle: .module))
        case .screenUnlocked:
            return (String(localized: "Screen unlocked", bundle: .module), String(localized: "Session resumed", bundle: .module))
        case .sleepDisabledChanged:
            let title = context.sleepDisabled.map { $0 ? String(localized: "System sleep turned off", bundle: .module) : String(localized: "System sleep restored", bundle: .module) }
            let value = context.sleepDisabled.map { $0 ? "1" : "0" } ?? String(localized: "Unknown value", bundle: .module)
            return (title ?? String(localized: "Sleep setting unconfirmed", bundle: .module), String(localized: "IOPMrootDomain.SleepDisabled = \(value)", bundle: .module))
        case .safetyRevertTriggered:
            return (String(localized: "Battery protection activated", bundle: .module), String(localized: "Clamshell protection paused. Checking sleep settings…", bundle: .module))
        case .remoteCommandExecuted:
            guard let peer = context.peerName else { return (String(localized: "Remote action", bundle: .module), "") }
            if let mode = context.mode { return (String(localized: "Mode changed remotely", bundle: .module), "\(peer) → \(mode.displayName)") }
            if let fingerprint = context.fingerprint {
                return (String(localized: "Paired a new iOS device", bundle: .module), String(localized: "\(peer) (fingerprint \(fingerprint))", bundle: .module))
            }
            return (String(localized: "Remote lock requested", bundle: .module), peer)
        }
    }
}
