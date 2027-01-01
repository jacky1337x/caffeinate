import Darwin
import Foundation
import Observation

/// Only aggregate measurements leave the sampler. Missing values are unknown.
struct PerformanceSample: Equatable, Codable, Sendable {
    let timestamp: Date
    let cpuPercent: Double?
    let usedMemoryBytes: UInt64?
    let totalMemoryBytes: UInt64?
    let receivedBytesPerSecond: Double?
    let sentBytesPerSecond: Double?
}

@MainActor
@Observable
final class PerformanceMonitor {
    struct CPU {
        let user, system, idle, nice: UInt32

        func percent(since old: CPU) -> Double? {
            // Check each counter before summing. Growth in one state must not
            // hide another state's wrap or reset.
            guard user >= old.user, system >= old.system, idle >= old.idle, nice >= old.nice else { return nil }
            let busy = UInt64(user - old.user) + UInt64(system - old.system) + UInt64(nice - old.nice)
            let total = busy + UInt64(idle - old.idle)
            return total > 0 ? Double(busy) * 100 / Double(total) : nil
        }
    }

    struct Traffic {
        let received, sent: UInt64
    }

    struct Reading {
        var cpu: CPU?
        var usedMemoryBytes: UInt64?
        var totalMemoryBytes: UInt64?
        var interfaces: [UInt16: Traffic]?

        func rates(since old: Reading, seconds: Double) -> (Double?, Double?) {
            guard let interfaces, let before = old.interfaces,
                  !interfaces.isEmpty, interfaces.keys == before.keys else { return (nil, nil) }
            var received = 0.0, sent = 0.0
            for (index, current) in interfaces {
                guard let previous = before[index], current.received >= previous.received,
                      current.sent >= previous.sent else { return (nil, nil) }
                received += Double(current.received - previous.received)
                sent += Double(current.sent - previous.sent)
            }
            return (received / seconds, sent / seconds)
        }
    }

    private let read: @MainActor () -> Reading
    @ObservationIgnored private var previous: (instant: ContinuousClock.Instant, reading: Reading)?
    private(set) var history: [PerformanceSample] = []
    var latest: PerformanceSample? { history.last }

    init(read: @escaping @MainActor () -> Reading = PerformanceMonitor.systemReading) {
        self.read = read
    }

    func reset() {
        history.removeAll(keepingCapacity: true)
        previous = nil
    }

    /// Called by the existing app timer. Match the diagnostics gap threshold
    /// and avoid connecting chart points across a suspension or clock jump.
    func sample(now: Date = Date(), instant: ContinuousClock.Instant = .now) {
        let current = read()
        var cpu: Double?
        var rates: (Double?, Double?) = (nil, nil)
        if let previous, let timestamp = latest?.timestamp {
            let elapsed = previous.instant.duration(to: instant)
            let wall = now.timeIntervalSince(timestamp)
            if elapsed > .zero, elapsed < .seconds(5), wall > 0, wall < 5 {
                if let ticks = previous.reading.cpu { cpu = current.cpu?.percent(since: ticks) }
                let parts = elapsed.components
                let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                rates = current.rates(since: previous.reading, seconds: seconds)
            } else {
                reset()
            }
        }
        previous = (instant, current)
        if history.count == 60 { history.removeFirst() }
        history.append(PerformanceSample(
            timestamp: now, cpuPercent: cpu,
            usedMemoryBytes: current.usedMemoryBytes, totalMemoryBytes: current.totalMemoryBytes,
            receivedBytesPerSecond: rates.0, sentBytesPerSecond: rates.1
        ))
    }

    private static func systemReading() -> Reading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let total = ProcessInfo.processInfo.physicalMemory
        return Reading(cpu: cpuTicks(host), usedMemoryBytes: memoryInUse(host, total: total),
                       totalMemoryBytes: total > 0 ? total : nil, interfaces: interfaceCounters())
    }

    private static func cpuTicks(_ host: host_t) -> CPU? {
        var stats = host_cpu_load_info_data_t()
        let words = MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == words else { return nil }
        let ticks = stats.cpu_ticks
        return CPU(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
    }

    /// Estimate resident anonymous (minus purgeable), wired and compressor
    /// memory. Excludes file-backed cache and uncompressed-size accounting.
    private static func memoryInUse(_ host: host_t, total: UInt64) -> UInt64? {
        var stats = vm_statistics64()
        let words = MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        // Older kernels may return a shorter structure. All fields used here
        // precede swapped_count, the first field added in revision 2.
        guard result == KERN_SUCCESS,
              let required = MemoryLayout<vm_statistics64>.offset(of: \.swapped_count),
              Int(count) * MemoryLayout<integer_t>.size >= required,
              host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return estimatedMemory(stats, pageSize: UInt64(pageSize), total: total)
    }

    static func estimatedMemory(_ stats: vm_statistics64, pageSize: UInt64, total: UInt64) -> UInt64? {
        guard pageSize > 0, stats.internal_page_count >= stats.purgeable_count else { return nil }
        let pages = UInt64(stats.internal_page_count - stats.purgeable_count)
            + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        guard total > 0, pages <= total / pageSize else { return nil }
        return pages * pageSize
    }

    /// NET_RT_IFLIST2 provides 64-bit byte counters. The 32-bit getifaddrs
    /// counters can wrap within a single sample interval on fast links.
    private static func interfaceCounters() -> [UInt16: Traffic]? {
        var query: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&query, UInt32(query.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = Data(count: size)
        return buffer.withUnsafeMutableBytes { bytes in
            guard sysctl(&query, UInt32(query.count), bytes.baseAddress, &size, nil, 0) == 0,
                  size <= bytes.count else { return nil }
            return parseInterfaces(UnsafeRawBufferPointer(rebasing: bytes.prefix(size)))
        }
    }

    static func parseInterfaces(_ bytes: UnsafeRawBufferPointer) -> [UInt16: Traffic]? {
        let headerSize = MemoryLayout<if_msghdr2>.size
        guard let nameOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { return nil }
        var counters: [UInt16: Traffic] = [:]
        var offset = 0
        while offset < bytes.count {
            // Every route message starts with a 16-bit length, version and type.
            guard bytes.count - offset >= 4 else { return nil }
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard length >= 4, length <= bytes.count - offset else { return nil }
            defer { offset += length }
            guard bytes[offset + 3] == RTM_IFINFO2 else { continue }
            guard bytes[offset + 2] == RTM_VERSION, length >= headerSize else { return nil }
            let header = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
            let active = IFF_UP | IFF_RUNNING
            guard header.ifm_flags & active == active,
                  header.ifm_flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }

            // Restrict to enN links (normally Wi-Fi and wired Ethernet).
            // Skip VPN, bridge and peer-to-peer layers that can duplicate traffic.
            let start = offset + headerSize
            guard header.ifm_addrs & RTA_IFP != 0, length >= headerSize + MemoryLayout<sockaddr_dl>.size else { return nil }
            let link = bytes.loadUnaligned(fromByteOffset: start, as: sockaddr_dl.self)
            let end = nameOffset + Int(link.sdl_nlen)
            guard link.sdl_family == AF_LINK, link.sdl_index == header.ifm_index,
                  end <= Int(link.sdl_len), Int(link.sdl_len) <= length - headerSize else { return nil }
            let name = bytes[(start + nameOffset)..<(start + end)]
            guard name.count > 2, name.starts(with: "en".utf8),
                  name.dropFirst(2).allSatisfy({ (48...57).contains($0) }) else { continue }
            counters[header.ifm_index] = Traffic(received: header.ifm_data.ifi_ibytes, sent: header.ifm_data.ifi_obytes)
        }
        return counters.isEmpty ? nil : counters
    }
}
