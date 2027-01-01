import SwiftUI
import CaffeinateCore

/// Shared semantic design tokens for both macOS and iOS Operate-mode surfaces.
/// Palette: restrained native system chrome with warm amber accent for active keep-awake,
/// emerald for verified E2EE / AC power, and red reserved strictly for lock/danger alerts.
public enum CaffeinateTheme {
    public static let awakeAmber = Color(red: 0.85, green: 0.47, blue: 0.04)
    public static let shieldIndigo = Color(red: 0.24, green: 0.46, blue: 0.86)
    public static let secureGreen = Color(red: 0.13, green: 0.62, blue: 0.34)
    public static let lockCrimson = Color(red: 0.80, green: 0.22, blue: 0.20)
    public static let warningOrange = Color(red: 0.88, green: 0.48, blue: 0.08)

    public static func accent(for mode: AwakeMode) -> Color {
        switch mode {
        case .off:
            return .secondary
        case .standard:
            return awakeAmber
        case .clamshellShield:
            return shieldIndigo
        }
    }

    public static func symbol(for mode: AwakeMode) -> String {
        switch mode {
        case .off:
            return "cup.and.saucer"
        case .standard:
            return "cup.and.saucer.fill"
        case .clamshellShield:
            return "shield.lefthalf.filled.badge.checkmark"
        }
    }

    public static func eventSymbol(for kind: DisplayEventKind) -> String {
        switch kind {
        case .displayConnected:
            return "display"
        case .displayDisconnected:
            return "display.trianglebadge.exclamationmark"
        case .displayReconfigured:
            return "rectangle.2.swap"
        case .virtualDisplayMounted:
            return "rectangle.dashed.badge.record"
        case .virtualDisplayUnmounted:
            return "rectangle.dashed"
        case .clamshellClosed:
            return "laptopcomputer.slash"
        case .clamshellOpened:
            return "laptopcomputer"
        case .powerSwitchedToAC:
            return "bolt.fill"
        case .powerSwitchedToBattery:
            return "battery.50percent"
        case .screenLocked:
            return "lock.fill"
        case .screenUnlocked:
            return "lock.open.fill"
        case .sleepDisabledChanged:
            return "moon.zzz"
        case .safetyRevertTriggered:
            return "exclamationmark.shield.fill"
        case .remoteCommandExecuted:
            return "iphone.radiowaves.left.and.right"
        }
    }

    public static func eventTint(for kind: DisplayEventKind) -> Color {
        switch kind {
        case .displayDisconnected, .safetyRevertTriggered:
            return warningOrange
        case .virtualDisplayMounted, .powerSwitchedToAC, .screenUnlocked:
            return secureGreen
        case .screenLocked:
            return lockCrimson
        case .remoteCommandExecuted:
            return shieldIndigo
        default:
            return .secondary
        }
    }
}

public enum DurationFormatter {
    public static func formatIdle(seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total < 60 {
            return String(localized: "\(String(total)) sec")
        }
        let mins = total / 60
        let secs = total % 60
        if mins < 60 {
            return secs > 0 ? String(localized: "\(String(mins)) min \(String(secs)) sec") : String(localized: "\(String(mins)) min")
        }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? String(localized: "\(String(hours)) hr \(String(remMins)) min") : String(localized: "\(String(hours)) hr")
    }

    public static func formatRemaining(until date: Date, now: Date = Date()) -> String {
        let remaining = max(0, Int(date.timeIntervalSince(now)))
        if remaining == 0 {
            return String(localized: "Ending soon")
        }
        let hours = remaining / 3600
        let mins = (remaining % 3600) / 60
        let secs = remaining % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}
