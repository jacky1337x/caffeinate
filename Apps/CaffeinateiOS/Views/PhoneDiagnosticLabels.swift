import Foundation

extension PhoneDiagnostics.Event {
    var displayName: String {
        switch self {
        case .launch: String(localized: "App launch")
        case .foreground: String(localized: "Entered foreground")
        case .background: String(localized: "Entered background")
        case .discovery: String(localized: "Mac discovery")
        case .network: String(localized: "Network status")
        case .camera: String(localized: "Camera")
        case .pairing: String(localized: "Pairing")
        case .connection: String(localized: "Connection")
        case .handshake: String(localized: "Secure handshake")
        case .sync: String(localized: "Status sync")
        case .retry: String(localized: "Retry")
        case .disconnect: String(localized: "Disconnection")
        case .unpair: String(localized: "Unpair")
        case .routes: String(localized: "Connection Settings")
        case .refresh: String(localized: "Refresh Status")
        case .awake: String(localized: "Keep Awake Controls")
        case .lock: String(localized: "Lock request")
        case .display: String(localized: "Work display request")
        case .battery: String(localized: "Battery Protection")
        case .notifications: String(localized: "Notifications")
        case .subscription: String(localized: "Alert subscription")
        }
    }
}

extension PhoneDiagnostics.Outcome {
    var displayName: String {
        switch self {
        case .started: String(localized: "Started")
        case .succeeded: String(localized: "Succeeded")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case .pending: String(localized: "Pending")
        case .unknown: String(localized: "Unknown")
        case .changed: String(localized: "Changed")
        case .unavailable: String(localized: "Unavailable")
        }
    }
}

extension PhoneDiagnostics.Reason {
    var displayName: String {
        switch self {
        case .invalidCode: String(localized: "Invalid pairing code")
        case .expired: String(localized: "Expired")
        case .invalidAddress: String(localized: "Invalid address or port")
        case .identity: String(localized: "Identity mismatch")
        case .denied: String(localized: "Access denied")
        case .timeout: String(localized: "Timed out")
        case .offline: String(localized: "Offline")
        case .refused: String(localized: "Connection refused")
        case .closed: String(localized: "Connection closed")
        case .transport: String(localized: "Network transport error")
        case .authentication: String(localized: "Authentication failed")
        case .storage: String(localized: "Storage error")
        case .protocolError: String(localized: "Protocol error")
        case .unsupported: String(localized: "Unsupported")
        case .remoteRejected: String(localized: "Remote request rejected")
        case .stale: String(localized: "Outdated status")
        case .busy: String(localized: "Busy")
        case .cameraUnavailable: String(localized: "Camera unavailable")
        case .other: String(localized: "Other error")
        }
    }
}
