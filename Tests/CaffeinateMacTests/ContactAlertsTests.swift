import CaffeinateCore
import Foundation
import Testing

@MainActor
struct ContactAlertsTests {
    @MainActor private final class Watch: ContactAlertService {
        var remote: ContactSubscription?
        var supported = true
        var subscribeCalls = 0
        var refreshCalls = 0
        var cancelled: [String] = []
        var holdSubscribe = false
        var holdRefresh = false
        var refreshedTokens: [String] = []
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()

        func inspect() async throws -> ContactSubscription? {
            guard supported else { throw RelayError.protocolViolation }
            return remote
        }
        func subscribe(id: String, deviceToken: String) async throws {
            subscribeCalls += 1
            if holdSubscribe {
                signal.finish()
                for await _ in gate {}
            }
            remote = ContactSubscription(id: id, active: false)
        }
        func refresh(id: String, deviceToken: String) async throws -> Bool {
            refreshCalls += 1
            refreshedTokens.append(deviceToken)
            if holdRefresh {
                signal.finish()
                for await _ in gate {}
            }
            return remote?.id == id
        }
        func cancel(id: String) async throws {
            cancelled.append(id)
            if remote?.id == id { remote = nil }
        }
    }

    private let peer = PairedPeer(id: UUID(), name: "Mac", identityPublicKey: Data(repeating: 1, count: 32))
    private let trust = TrustStore(storage: InMemorySecureStorage())
    private let routes = RemoteRouteStore(storage: InMemorySecureStorage())
    private let watch = Watch()
    private let endpoint = "wss://relay.example.com/v1/relay"

    private func prepare() throws -> ContactAlerts {
        trust.upsertPeer(peer)
        var draft = RemoteRouteDraft()
        draft.useRelay = true
        draft.endpoint = endpoint
        draft.secret = RelayConfiguration.generateSecret()
        draft.token = UUID().uuidString
        _ = try routes.save(draft, for: peer)
        return launch()
    }

    private func launch() -> ContactAlerts {
        ContactAlerts(trust: trust, routes: routes, service: { [watch] _ in watch })
    }

    @Test func noPromptBeforeConsentAndRefreshCannotCreateSubscriptions() async throws {
        let alerts = try prepare()
        var requests: [Bool] = []
        await alerts.start { requests.append($0); return "test" }
        #expect(requests.isEmpty)
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        let subscription = try #require(watch.remote)
        #expect(subscription.id.utf8.count == 32 && subscription.id.allSatisfy(\.isHexDigit))
        #expect(alerts.status(peer) == .waiting && requests == [true])
        watch.remote = ContactSubscription(id: subscription.id, active: true)
        await alerts.update(peer, action: .check)
        #expect(alerts.status(peer) == .active)
        let reopened = launch()
        await reopened.start { requests.append($0); return "new" }
        await reopened.refresh(token: "new")
        #expect(requests == [true, false])
        #expect(watch.refreshCalls == 1)
        watch.remote = nil
        await reopened.refresh(token: "rotated")
        #expect(watch.refreshCalls == 2 && watch.subscribeCalls == 1)
        #expect(reopened.status(peer) == nil && reopened.issues[peer.id] != nil)
        await launch().start { _ in Issue.record("Unexpected registration after expiry"); return "" }
    }

    @Test func unsupportedRelayAndDeniedPermissionNeverSendToken() async throws {
        let alerts = try prepare()
        var prompts = 0
        await alerts.start { _ in prompts += 1; throw PushIssue.permission }
        watch.supported = false
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        #expect(prompts == 0 && alerts.issues[peer.id] != nil)
        watch.supported = true
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        #expect(prompts == 1 && alerts.issues[peer.id] == PushIssue.permission.localizedDescription)
        #expect(watch.subscribeCalls == 0 && alerts.status(peer) == nil)
    }

    @Test func disableRemovesKeychainEntryAndCancelsOnlyItsID() async throws {
        let alerts = try prepare()
        await alerts.start { _ in "test" }
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        let id = try #require(watch.remote?.id)
        await alerts.update(peer, action: .disable)
        #expect(watch.cancelled == [id] && watch.remote == nil)
        #expect(launch().status(peer) == nil && alerts.status(peer) == nil)
    }

    @Test func relayPriorityChangesKeepTheOriginalSubscription() async throws {
        let alerts = try prepare()
        await alerts.start { _ in "test" }
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        let original = try #require(watch.remote)
        var draft = RemoteRouteDraft(try routes.load(peer))
        let added = draft.addRelay()
        draft.relays[1].endpoint = "wss://another.example.com/v1/relay"
        draft.relays[1].token = UUID().uuidString
        draft.relays[1].secret = RelayConfiguration.generateSecret()
        draft.moveRelay(added, by: -1)
        let updated = try routes.save(draft, for: peer)
        alerts.routeChanged(peer, to: updated.relayForAlerts(endpoint: alerts.subscriptionEndpoint(peer)))
        #expect(updated.alertRelay?.endpoint.absoluteString != endpoint)
        #expect(alerts.subscriptionEndpoint(peer) == endpoint && watch.cancelled.isEmpty)
        let reopened = launch()
        #expect(reopened.subscriptionEndpoint(peer) == endpoint)
        await reopened.start { _ in "rotated" }
        #expect(watch.subscribeCalls == 1 && watch.refreshCalls == 1)
        draft = RemoteRouteDraft(updated)
        draft.relays[1].enabled = false
        let disabled = try routes.save(draft, for: peer)
        reopened.routeChanged(peer, to: disabled.relayForAlerts(endpoint: reopened.subscriptionEndpoint(peer)))
        #expect(reopened.status(peer) == nil && launch().subscriptionEndpoint(peer) == nil)
        for _ in 0..<100 where watch.cancelled.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(watch.cancelled == [original.id])
    }

    @Test(arguments: [false, true])
    func hostedAndSelfHostedRoutesNeverInheritEachOthersSubscriptions(legacy: Bool) async throws {
        let mac = DeviceIdentity()
        let workstation = PairedPeer(id: mac.deviceId, name: "Mac", identityPublicKey: mac.publicKeyData)
        trust.upsertPeer(workstation)
        if legacy {
            let old = try RelayConfiguration(endpoint: RelayConfiguration.hostedEndpoint,
                                             token: UUID().uuidString, secret: RelayConfiguration.generateSecret())
            try routes.seedLegacyRelay(old, for: workstation)
        } else {
            try routes.installHostedRelay(.automaticHosted(), for: workstation)
        }
        let hostedWatch = Watch()
        func open() -> ContactAlerts {
            ContactAlerts(trust: trust, routes: routes) { [watch] in $0.isHosted ? hostedWatch : watch }
        }
        var draft = RemoteRouteDraft(try routes.load(workstation))
        let hostedID = draft.relays[0].id
        draft.addRelay()
        draft.endpoint = endpoint
        draft.token = UUID().uuidString
        draft.secret = RelayConfiguration.generateSecret()
        let saved = try routes.save(draft, for: workstation)
        let alerts = open()
        await alerts.start { _ in "first" }
        await alerts.update(workstation, action: .enable(endpoint: endpoint))
        let original = try #require(watch.remote)

        // An older installation may already have a self-hosted subscription
        // even though the hosted route comes first in its saved order.
        draft = RemoteRouteDraft(saved)
        draft.moveRelay(hostedID, by: -1)
        let reordered = try routes.save(draft, for: workstation)
        let upgraded = open()
        await upgraded.start { _ in "after-upgrade" }
        #expect(upgraded.subscriptionEndpoint(workstation) == endpoint)
        #expect(watch.refreshedTokens == ["after-upgrade"])
        #expect(hostedWatch.subscribeCalls == 0 && hostedWatch.refreshCalls == 0)
        await upgraded.update(workstation, action: .disable)
        #expect(watch.cancelled == [original.id] && hostedWatch.cancelled.isEmpty)

        await upgraded.update(workstation, action: .enable(endpoint: RelayConfiguration.hostedEndpoint))
        let subscription = try #require(hostedWatch.remote)
        #expect(upgraded.status(workstation) == .waiting)
        draft = RemoteRouteDraft(reordered)
        draft.moveRelay(hostedID, by: 1)
        let updated = try routes.save(draft, for: workstation)
        upgraded.routeChanged(workstation, to: updated.relayForAlerts(endpoint: upgraded.subscriptionEndpoint(workstation)))
        let reopened = open()
        await reopened.start { _ in "rotated" }
        #expect(reopened.subscriptionEndpoint(workstation) == RelayConfiguration.hostedEndpoint)
        #expect(hostedWatch.refreshedTokens == ["rotated"] && watch.refreshCalls == 1)
        hostedWatch.remote = .init(id: subscription.id, active: true)
        await reopened.update(workstation, action: .check)
        #expect(reopened.status(workstation) == .active)
        draft.relays[1].enabled = false
        let disabled = try routes.save(draft, for: workstation)
        reopened.routeChanged(workstation, to: disabled.relayForAlerts(endpoint: reopened.subscriptionEndpoint(workstation)))
        for _ in 0..<100 where hostedWatch.cancelled.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hostedWatch.cancelled == [subscription.id] && watch.cancelled == [original.id])
        #expect(open().status(workstation) == nil && watch.subscribeCalls == 1)
    }

    @Test func newEnrollmentCannotInheritAPushSubscriptionWithTheSameRouteSecret() async throws {
        trust.upsertPeer(peer)
        let original = RelayConfiguration.automaticHosted()
        try routes.installHostedRelay(original, for: peer)
        let alerts = launch()
        await alerts.start { _ in "first" }
        await alerts.update(peer, action: .enable(endpoint: RelayConfiguration.hostedEndpoint))
        try #require(alerts.status(peer) == .waiting)

        // Model an interrupted replacement before the previous consent record was cleared.
        let decoder = JSONDecoder()
        var fields = try decoder.decode([String: String].self, from: JSONEncoder().encode(original))
        fields["enrollment"] = RelayConfiguration.generateSecret()
        let changed = try decoder.decode(RelayConfiguration.self, from: JSONEncoder().encode(fields))
        try routes.remove(peer)
        try routes.installHostedRelay(changed, for: peer)
        let reopened = launch()
        #expect(reopened.status(peer) == nil)
        await reopened.start { _ in Issue.record("Unexpected token refresh"); return "" }
        #expect(watch.refreshCalls == 0)
    }

    @Test func pinRevokedDuringPermissionPromptPreventsSubscription() async throws {
        let alerts = try prepare()
        await alerts.start { _ in
            trust.removePeer(id: peer.id)
            return "test"
        }
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        #expect(alerts.status(peer) == nil && watch.subscribeCalls == 0)
    }

    @Test func tokenRotationWhileRefreshingUsesTheLatestValue() async throws {
        let alerts = try prepare()
        await alerts.start { _ in "test" }
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        watch.holdRefresh = true
        let first = Task { await alerts.refresh(token: "first") }
        for await _ in watch.ready {}
        #expect(watch.refreshCalls == 1)
        await alerts.refresh(token: "second")
        await alerts.refresh(token: "latest")
        watch.holdRefresh = false
        watch.release.finish()
        await first.value
        for _ in 0..<100 where watch.refreshCalls < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(watch.refreshedTokens == ["first", "latest"])
    }

    @Test func relayRemovalDuringEnrollmentCancelsLateSuccess() async throws {
        let alerts = try prepare()
        await alerts.start { _ in "test" }
        watch.holdSubscribe = true
        let operation = Task { await alerts.update(peer, action: .enable(endpoint: endpoint)) }
        for await _ in watch.ready {}
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        #expect(watch.subscribeCalls == 1)
        try routes.remove(peer)
        alerts.routeChanged(peer, to: nil)
        watch.release.finish()
        await operation.value
        #expect(watch.remote == nil && watch.cancelled.count == 1)
        #expect(alerts.status(peer) == nil && !alerts.busy(peer))
    }

    @Test(arguments: [RemoteRoute.local, .privateNetwork, .relay])
    func noAutomaticTokenTransferToExcludedOrReplacedRoutes(mode: RemoteRoute) async throws {
        let alerts = try prepare()
        await alerts.start { _ in "test" }
        await alerts.update(peer, action: .enable(endpoint: endpoint))
        var draft = RemoteRouteDraft(try routes.load(peer))
        draft.mode = mode
        draft.host = "mac.private"
        draft.port = "4555"
        draft.token = UUID().uuidString
        draft.secret = RelayConfiguration.generateSecret()
        let changed = try routes.save(draft, for: peer)
        // A restart between the route write and cleanup must fail closed.
        let restarted = launch()
        #expect(restarted.status(peer) == nil)
        await restarted.start { _ in Issue.record("Transferred consent"); return "" }
        alerts.routeChanged(peer, to: changed.alertRelay)
        #expect(alerts.status(peer) == nil && watch.refreshCalls == 0)
    }
}
