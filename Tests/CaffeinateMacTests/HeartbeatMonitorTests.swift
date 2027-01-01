import CaffeinateCore
import Foundation
import Testing

@MainActor
struct HeartbeatMonitorTests {
    private let phone = PairedPeer(id: UUID(), name: "Phone", identityPublicKey: Data(repeating: 8, count: 32))
    private let profiles = RelayProfiles(storage: InMemorySecureStorage())
    private let id = String(repeating: "b", count: 32)

    @MainActor private final class Service: HeartbeatService {
        var subscription: ContactSubscription?
        var beats: [String] = []
        var cancelled: [String] = []
        var unavailable = false
        var pauseCheck = false
        var pending: CheckedContinuation<Void, Never>?

        func inspect() async -> ContactSubscription? {
            if pauseCheck { await withCheckedContinuation { pending = $0 } }
            return subscription
        }

        func beat(id: String) async throws -> Bool {
            beats.append(id)
            if unavailable { throw ContactWatchError.unavailable }
            return subscription?.id == id
        }

        func cancel(id: String) async throws {
            cancelled.append(id)
            if unavailable { throw ContactWatchError.unavailable }
            if subscription?.id == id { subscription = nil }
        }
    }

    private func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ContactWatchError.unavailable
    }

    private func fixture(_ service: Service, hosted: Bool = false) throws -> (RelayConfiguration, HeartbeatMonitor) {
        let config = try RelayConfiguration(endpoint: hosted ? RelayConfiguration.hostedEndpoint : "wss://relay.example.org/v1/relay",
                                              token: UUID().uuidString, secret: RelayConfiguration.generateSecret())
        try profiles.save(config, peer: phone)
        return (config, HeartbeatMonitor(profiles: profiles, interval: .milliseconds(20)) { _ in service })
    }

    @Test func doesNotSendWithoutSubscriptionAndDropsStaleInspection() async throws {
        let service = Service()
        let (relay, monitor) = try fixture(service)
        monitor.start(phone, relay: relay)
        try await wait { monitor.states[phone.id]?.enabled == false }
        #expect(service.beats.isEmpty && service.cancelled.isEmpty)
        service.pauseCheck = true
        service.subscription = .init(id: id, active: false)
        monitor.start(phone, relay: relay)
        try await wait { service.pending != nil }
        monitor.stop(phone.id)
        service.pending?.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.beats.isEmpty && monitor.states.isEmpty)
        #expect(try profiles.entry(phone)?.subscription == nil)
    }

    @Test func confirmationUpdatesOnlyTheSelectedRouteAfterAnUnrelatedEdit() async throws {
        let service = Service()
        service.pauseCheck = true
        service.subscription = .init(id: id, active: false)
        let (_, monitor) = try fixture(service)
        var entry = try #require(try profiles.entry(phone))
        let selected = entry.routes[0]
        let other = try RelayConfiguration(endpoint: "wss://another.example.org/v1/relay",
                                           token: UUID().uuidString, secret: RelayConfiguration.generateSecret())
        entry.add(other)
        try profiles.save(entry, peer: phone)
        monitor.start(phone, route: selected, in: entry)
        try await wait { service.pending != nil }
        monitor.start(phone, route: entry.routes[1], in: entry)
        #expect(monitor.routeIDs[phone.id] == selected.id)
        entry.routes.swapAt(0, 1)
        entry.routes[0].enabled = false
        try profiles.save(entry, peer: phone)
        service.pending?.resume()
        try await wait { monitor.states[phone.id] == .active }
        let saved = try #require(try profiles.entry(phone))
        #expect(saved.heartbeat?.routeID == selected.id && saved.subscription == id)
        #expect(saved.routes == entry.routes)
        monitor.shutdown()
        var reordered = saved
        reordered.routes[0].enabled = true
        try profiles.save(reordered, peer: phone)
        monitor.start(phone, relay: other, restoring: id)
        #expect(monitor.states.isEmpty && monitor.routeIDs.isEmpty)
        monitor.start(phone, relay: selected.configuration, restoring: id)
        try await wait { monitor.states[phone.id] == .active }
        monitor.stop(phone.id)
        try await wait { !service.cancelled.isEmpty }
        #expect(try profiles.entry(phone)?.routes == reordered.routes)
        #expect(try profiles.entry(phone)?.heartbeat == nil)
    }

    @Test func replacingARouteDuringInspectionCannotRestoreItsOldCredentials() async throws {
        let service = Service()
        service.pauseCheck = true
        service.subscription = .init(id: id, active: false)
        let (relay, monitor) = try fixture(service)
        monitor.start(phone, relay: relay)
        try await wait { service.pending != nil }
        let replacement = try RelayConfiguration(endpoint: relay.endpoint.absoluteString, token: UUID().uuidString,
                                                   secret: RelayConfiguration.generateSecret())
        try profiles.save(replacement, peer: phone)
        service.pending?.resume()
        try await wait { monitor.states[phone.id]?.enabled == false }
        #expect(service.beats.isEmpty)
        #expect(try profiles.load(phone) == replacement)
        #expect(try profiles.entry(phone)?.heartbeat == nil)
    }

    @Test(arguments: [false, true])
    func retriesOfflineAndReestablishesOnlyThePreviouslyAuthorizedSubscription(hosted: Bool) async throws {
        let service = Service()
        service.subscription = .init(id: id, active: false)
        service.unavailable = true
        let (relay, monitor) = try fixture(service, hosted: hosted)
        monitor.start(phone, relay: relay)
        try await wait { monitor.states[phone.id] == .retrying }
        service.unavailable = false
        try await wait { monitor.states[phone.id] == .active }
        monitor.shutdown()
        let saved = try #require(try profiles.entry(phone)?.subscription)
        #expect(saved == id && service.cancelled.isEmpty)
        let count = service.beats.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.beats.count == count)
        service.subscription = .init(id: String(repeating: "c", count: 32), active: false)
        monitor.start(phone, relay: relay, restoring: saved)
        try await wait { monitor.states[phone.id]?.enabled == false }
        #expect(try profiles.entry(phone)?.subscription == nil)
        #expect(service.beats.allSatisfy { $0 == saved })
        #expect(service.cancelled.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func stoppingHaltsTheTimerEvenWhenRemoteCancellationFails(offline: Bool, hosted: Bool) async throws {
        let service = Service()
        service.subscription = .init(id: id, active: false)
        let (relay, monitor) = try fixture(service, hosted: hosted)
        monitor.start(phone, relay: relay)
        try await wait { service.beats.count >= 2 }
        service.unavailable = offline
        monitor.stop(phone.id)
        let count = service.beats.count
        try await wait { !service.cancelled.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.cancelled == [id] && service.beats.count == count)
        #expect(try profiles.entry(phone)?.subscription == nil)
        #expect((monitor.warning != nil) == offline)
    }
}
