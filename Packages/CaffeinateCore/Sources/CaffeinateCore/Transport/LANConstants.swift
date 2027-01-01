import Foundation
import Network
#if canImport(Darwin)
import Darwin
#endif

public enum LANConstants {
    public static let bonjourServiceType = "_caffeinate._tcp"
    public static let bonjourDomain = "local."
    public static let txtDeviceIdKey = "id"
    public static let txtFingerprintKey = "fp"
    public static let txtVersionKey = "v"
    public static let txtNameKey = "name"
}

/// Discovered macOS Caffeinate host on the local network via Bonjour.
public struct DiscoveredHost: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let serviceName: String
    public let deviceId: UUID?
    public let fingerprint: String?
    public let endpoint: NWEndpoint

    public init(
        id: String,
        serviceName: String,
        deviceId: UUID?,
        fingerprint: String?,
        endpoint: NWEndpoint
    ) {
        self.id = id
        self.serviceName = serviceName
        self.deviceId = deviceId
        self.fingerprint = fingerprint
        self.endpoint = endpoint
    }
}

/// Best-effort local LAN IPv4 discovery for QR pairing hints (fallback when mDNS is unavailable).
public enum LocalNetworkAddress {
    public static func primaryLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var current: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = current {
            defer { current = addr.pointee.ifa_next }
            let flags = Int32(addr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = addr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: addr.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = hostBuffer.withUnsafeBufferPointer { buf -> String in
                let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            if ip.hasPrefix("169.254.") { continue }

            if name == "en0" || name == "en1" || name.hasPrefix("en") {
                return ip
            }
            if fallback == nil {
                fallback = ip
            }
        }
        return fallback
    }
}
