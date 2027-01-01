import CaffeinateCore
import Foundation
import Network
import dnssd

extension PhoneDiagnostics.Reason {
    /// Classify by type and code. Error descriptions, URLs and userInfo can contain
    /// untrusted responses and private endpoints, so never interpolate them.
    static func classify(_ error: any Error) -> Self {
        switch error {
        case let error as CaffeinateClientError:
            switch error {
            case .commandTimedOut: .timeout
            case .connectionClosed, .notConnected: .closed
            case .invalidEndpoint: .invalidAddress
            case .serverRejected: .remoteRejected
            }
        case let error as CaffeinateCryptoError:
            switch error {
            case .invalidPairingPayload: .invalidCode
            case .pairingExpired: .expired
            case .unsupportedProtocolVersion: .unsupported
            case .identityKeyMismatch: .identity
            case .unauthorizedPeer, .invalidSignature, .invalidPairingProof, .invalidCiphertext: .authentication
            default: .protocolError
            }
        case let error as RemoteRouteError:
            switch error {
            case .endpoint, .privateAddress, .reservedHosted: .invalidAddress
            case .credentials: .authentication
            case .stale: .stale
            case .identity: .identity
            case .storage: .storage
            case .unavailable: .offline
            }
        case let error as RelayError:
            switch error {
            case .offline: .offline
            case .busy: .busy
            case .unavailable: .transport
            case .rejected: .authentication
            case .invalidConfiguration: .invalidAddress
            case .protocolViolation, .invalidFrame: .protocolError
            }
        case let error as NWError:
            switch error {
            case .posix(.ETIMEDOUT): .timeout
            case .posix(.ECONNREFUSED): .refused
            case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH): .offline
            case .posix(.EPERM), .posix(.EACCES): .denied
            case .dns(let code) where code == kDNSServiceErr_PolicyDenied: .denied
            case .tls: .authentication
            default: .transport
            }
        case let error as URLError:
            switch error.code {
            case .timedOut: .timeout
            case .notConnectedToInternet: .offline
            case .cannotConnectToHost: .refused
            case .badURL, .unsupportedURL: .invalidAddress
            default: .transport
            }
        case is KeychainError: .storage
        case is WireFramingError, is DecodingError: .protocolError
        default: .other
        }
    }
}

extension PhoneDiagnostics.Outcome {
    static func displayResult(_ display: WorkDisplayStatus?, mounting: Bool) -> Self {
        switch display?.state {
        case .online where mounting && display?.displayID != nil: .succeeded
        case .saved where !mounting: .succeeded
        case .connecting where mounting: .pending
        case .failed: .failed
        default: .unknown
        }
    }
}

extension RemoteCommand {
    var diagnosticEvent: PhoneDiagnostics.Event {
        switch self {
        case .setAwake: .awake
        case .setAutoRevertOnBattery: .battery
        case .setWorkDisplay: .display
        case .lockScreen: .lock
        case .getStatus, .ping: .refresh
        }
    }
}
