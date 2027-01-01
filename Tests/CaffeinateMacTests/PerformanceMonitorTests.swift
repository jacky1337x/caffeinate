import Darwin
import Foundation
import Testing

@MainActor
struct PerformanceMonitorTests {
    private typealias Reading = PerformanceMonitor.Reading
    @MainActor private final class Source {
        var value = Reading()
    }

    private let source = Source()
    private let date = Date(timeIntervalSince1970: 1_000)
    private let start = ContinuousClock.now

    @Test func computesBusyShareAndLinkRatesFromElapsedTime() throws {
        source.value = Reading(
            cpu: .init(user: 100, system: 50, idle: 300, nice: 10),
            usedMemoryBytes: 64, totalMemoryBytes: 256,
            interfaces: [1: .init(received: 900, sent: 10), 2: .init(received: 400, sent: 40)]
        )
        let monitor = PerformanceMonitor { source.value }
        monitor.sample(now: date, instant: start)
        let first = try #require(monitor.latest)
        #expect(first.cpuPercent == nil && first.receivedBytesPerSecond == nil && first.sentBytesPerSecond == nil)
        #expect(first.usedMemoryBytes == 64 && first.totalMemoryBytes == 256)
        source.value.cpu = .init(user: 115, system: 59, idle: 370, nice: 16)
        source.value.interfaces = [1: .init(received: 1_000, sent: 200), 2: .init(received: 500, sent: 50)]
        // The denominator is monotonic time, even if the wall clock slews.
        monitor.sample(now: date.addingTimeInterval(2), instant: start + .milliseconds(2_500))
        let second = try #require(monitor.latest)
        #expect(second.cpuPercent == 30)
        #expect(second.receivedBytesPerSecond == 80 && second.sentBytesPerSecond == 80)
        monitor.sample(now: date.addingTimeInterval(4), instant: start + .seconds(4))
        let idle = try #require(monitor.latest)
        #expect(idle.cpuPercent == nil)
        #expect(idle.receivedBytesPerSecond == 0 && idle.sentBytesPerSecond == 0)
    }

    @Test func wrapsAndTopologyChangesInvalidateExactlyOneInterval() {
        source.value = Reading(cpu: .init(user: .max, system: 0, idle: 0, nice: 0),
                               interfaces: [1: .init(received: .max, sent: 3)])
        let monitor = PerformanceMonitor { source.value }
        monitor.sample(now: date, instant: start)
        source.value.cpu = .init(user: 0, system: .max, idle: 500, nice: 0)
        source.value.interfaces = [1: .init(received: 1, sent: 4)]
        monitor.sample(now: date.addingTimeInterval(2), instant: start + .seconds(2))
        #expect(monitor.latest?.cpuPercent == nil && monitor.latest?.receivedBytesPerSecond == nil)
        source.value.cpu = .init(user: 2, system: .max, idle: 502, nice: 0)
        source.value.interfaces = [1: .init(received: 5, sent: 8)]
        monitor.sample(now: date.addingTimeInterval(4), instant: start + .seconds(4))
        #expect(monitor.latest?.cpuPercent == 50 && monitor.latest?.receivedBytesPerSecond == 2)
        source.value.interfaces = [2: .init(received: 99_999, sent: 99_999)]
        monitor.sample(now: date.addingTimeInterval(6), instant: start + .seconds(6))
        #expect(monitor.latest?.receivedBytesPerSecond == nil && monitor.latest?.sentBytesPerSecond == nil)
    }

    @Test func errorsAndSuspendGapsCannotLeakEarlierRates() throws {
        source.value = Reading(cpu: .init(user: 0, system: 0, idle: 0, nice: 0),
                               interfaces: [1: .init(received: 10, sent: 20)])
        let monitor = PerformanceMonitor { source.value }
        monitor.sample(now: date, instant: start)
        source.value = Reading()
        monitor.sample(now: date.addingTimeInterval(2), instant: start + .seconds(2))
        let missing = try #require(monitor.latest)
        #expect(missing.cpuPercent == nil && missing.usedMemoryBytes == nil && missing.totalMemoryBytes == nil)
        #expect(missing.receivedBytesPerSecond == nil && missing.sentBytesPerSecond == nil)
        source.value = Reading(cpu: .init(user: 50, system: 50, idle: 0, nice: 0),
                               interfaces: [1: .init(received: 500, sent: 600)])
        monitor.sample(now: date.addingTimeInterval(4), instant: start + .seconds(4))
        #expect(monitor.latest?.cpuPercent == nil && monitor.latest?.receivedBytesPerSecond == nil)

        source.value.cpu = .init(user: 50, system: 60, idle: 0, nice: 0)
        monitor.sample(now: date.addingTimeInterval(6), instant: start + .seconds(9))
        #expect(monitor.history.count == 1 && monitor.latest?.cpuPercent == nil)
        #expect(monitor.latest?.receivedBytesPerSecond == nil)
        monitor.sample(now: date, instant: start + .seconds(11))
        #expect(monitor.history.count == 1 && monitor.latest?.timestamp == date)
        #expect(monitor.latest?.sentBytesPerSecond == nil)
    }

    @Test func historyIsBoundedAndResetDropsBaseline() {
        let reading = Reading(interfaces: [1: .init(received: 10, sent: 20)])
        let monitor = PerformanceMonitor { reading }
        for index in 0..<80 {
            monitor.sample(now: date.addingTimeInterval(Double(index)), instant: start + .seconds(index))
        }
        #expect(monitor.history.count == 60)
        #expect(monitor.history.first?.timestamp == date.addingTimeInterval(20))
        #expect(monitor.latest?.timestamp == date.addingTimeInterval(79))
        monitor.reset()
        #expect(monitor.latest == nil && monitor.history.isEmpty)
        monitor.sample(now: date.addingTimeInterval(80), instant: start + .seconds(80))
        #expect(monitor.latest?.sentBytesPerSecond == nil)
    }

    @Test func memoryExcludesFileCacheAndUsesCompressedPhysicalSize() {
        var stats = vm_statistics64()
        stats.internal_page_count = 20
        stats.purgeable_count = 4
        stats.wire_count = 1
        stats.compressor_page_count = 3
        stats.external_page_count = 15
        stats.total_uncompressed_pages_in_compressor = 99
        let pageSize: UInt64 = 16_384
        let total = pageSize * 32
        #expect(PerformanceMonitor.estimatedMemory(stats, pageSize: pageSize, total: total) == 20 * pageSize)
        #expect(PerformanceMonitor.estimatedMemory(stats, pageSize: 0, total: total) == nil)
        #expect(PerformanceMonitor.estimatedMemory(stats, pageSize: pageSize, total: pageSize) == nil)
        stats.purgeable_count = 30
        #expect(PerformanceMonitor.estimatedMemory(stats, pageSize: pageSize, total: total) == nil)
    }

    @Test func interfacesExcludeVirtualAndDuplicateLinksAndKeep64BitCounters() throws {
        let first = link("en1", index: 2, received: 8_000_000_000)
        let other = link("en10", index: 4, received: 12)
        let ignored = link("lo0", index: 1) + link("utun0", index: 3) + link("bridge0", index: 5)
            + link("en3", index: 6, flags: IFF_UP)
            + link("en4", index: 7, flags: IFF_UP | IFF_RUNNING | IFF_LOOPBACK)
            + link("en5", index: 8, flags: IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
            + link("enX", index: 9)
        let input = first + ignored + first + other
        let rates = try #require(input.withUnsafeBytes { PerformanceMonitor.parseInterfaces($0) })
        #expect(rates.count == 2)
        #expect(rates[2]?.received == 8_000_000_000 && rates[4]?.received == 12)
        #expect(ignored.withUnsafeBytes { PerformanceMonitor.parseInterfaces($0) } == nil)
        #expect(input.dropLast().withUnsafeBytes { PerformanceMonitor.parseInterfaces($0) } == nil)
        #expect(Data(repeating: 0, count: 4).withUnsafeBytes { PerformanceMonitor.parseInterfaces($0) } == nil)
    }

    private func link(_ name: String, index: UInt16, received: UInt64 = 0,
                      flags: Int32 = IFF_UP | IFF_RUNNING) -> Data {
        var header = if_msghdr2()
        var link = sockaddr_dl()
        header.ifm_msglen = UInt16(MemoryLayout.size(ofValue: header) + MemoryLayout.size(ofValue: link))
        header.ifm_type = UInt8(RTM_IFINFO2)
        header.ifm_version = UInt8(RTM_VERSION)
        header.ifm_addrs = RTA_IFP
        header.ifm_index = index
        header.ifm_flags = flags
        header.ifm_data.ifi_ibytes = received
        link.sdl_len = UInt8(MemoryLayout.size(ofValue: link))
        link.sdl_family = UInt8(AF_LINK)
        link.sdl_index = index
        link.sdl_nlen = UInt8(name.utf8.count)
        withUnsafeMutableBytes(of: &link.sdl_data) { $0.copyBytes(from: name.utf8) }
        return withUnsafeBytes(of: &header) { Data($0) } + withUnsafeBytes(of: &link) { Data($0) }
    }
}
