import Foundation
import Network
import Observation
import CaffeinateCore

/// Central iOS state managing Bonjour LAN discovery, Keychain-pinned Mac identities,
/// the E2EE `CaffeinateClient` session, and remote commands.
@MainActor
@Observable
final class RemoteStore {
    enum Feedback { case success, warning, error }
    private let clientName: String
    private let triggerHaptic: (Feedback) -> Void
    private(set) var discoveredHosts: [DiscoveredHost] = []
    var pairedPeers: [PairedPeer] = []
    private(set) var connectionState: ClientConnectionState = .disconnected
    private var status = RemoteStatus()
    private var connectionID = UUID()
    private var commandID = UUID()
    @ObservationIgnored private var confirmationTimeout: Task<Void, Never>?
    // A dropped reply doesn't prove that the Mac rejected the change.
    @ObservationIgnored private var pendingChange: PhoneDiagnostics.Event?
    @ObservationIgnored private var mounting: Set<UUID> = []
    var snapshot: MacPowerSnapshot? { status.snapshot }
    var lastReport: RemoteStatus.LastReport? { status.lastReport }
    var lastSync: Date? { status.lastSync }
    var currentMonitoring: MonitoringSummary? { status.currentMonitoring() }
    var monitoringHistory: [MonitoringSummary] { status.monitoringHistory }
    var lockPending: Bool { status.lock == .pending }
    var lockResultUnknown: Bool { status.lock == .unknown }
    var pendingDisplay: UUID? { status.pendingDisplay }
    var displayResultUnknown: Bool { status.displayResultUnknown }
    private(set) var isSendingCommand = false
    var toastMessage: String?
    var errorMessage: String?

    private let trustStore: TrustStore
    private var browser: CaffeinateBrowser?
    private var client: CaffeinateClient?
    private var activePeerID: UUID?
    private var inBackground = false
    private var allowAutoConnect = true
    private let routes: RemoteRouteStore
    private let allowRelayConnections: Bool
    let contactAlerts: ContactAlerts
    let diagnostics: PhoneDiagnostics
    private(set) var currentRoute: RemoteRoute?
    private(set) var currentRelayHost: String?
    @ObservationIgnored private var hostedSetup: Task<Void, Never>?
    @ObservationIgnored private var directRetry: Task<Void, Never>?
    @ObservationIgnored private var directCandidate: (id: UUID, client: CaffeinateClient, closed: Bool)?
    @ObservationIgnored private var automatic = false
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retryDelay = 1
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var networkPath: NetworkPath?
    @ObservationIgnored private var pathCheck: Task<Void, Never>?
    @ObservationIgnored private var race: RouteRace?
    private var initialSync = false
    private(set) var retrying = false

    func routeDraft(for peer: PairedPeer) throws -> RemoteRouteDraft {
        guard trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
            throw RemoteRouteError.identity
        }
        return RemoteRouteDraft(try routes.load(peer))
    }

    func saveRoutes(_ draft: RemoteRouteDraft?, for peer: PairedPeer) throws {
        let updated: RemoteRoutes
        do {
            guard trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
                throw RemoteRouteError.identity
            }
            updated = try routes.save(draft, for: peer)
        } catch {
            diagnostics.record(.routes, .failed, reason: .classify(error))
            throw error
        }
        diagnostics.record(.routes, .changed, route: updated.mode)
        if activePeerID == peer.id { hostedSetup?.cancel() }
        contactAlerts.routeChanged(peer, to: updated.relayForAlerts(endpoint: contactAlerts.subscriptionEndpoint(peer)))
        if activePeerID == peer.id, allowAutoConnect {
            // Editing standby relays must not interrupt a live local session.
            if connectedPeer?.id == peer.id, currentRoute == .local,
               updated.mode == .automatic || updated.mode == .local { return }
            closeConnection()
            scheduleRetry(delay: 0)
        }
    }

    init(clientName: String, trustStore: TrustStore, routeStorage: any SecureKeyStorage, browseBonjour: Bool = true,
         diagnostics: PhoneDiagnostics = PhoneDiagnostics(), allowRelayConnections: Bool = true,
         triggerHaptic: @escaping (Feedback) -> Void) {
        self.diagnostics = diagnostics
        diagnostics.record(.launch, .started)
        self.clientName = clientName
        self.trustStore = trustStore
        let routes = RemoteRouteStore(storage: routeStorage)
        self.routes = routes
        self.allowRelayConnections = allowRelayConnections
        self.contactAlerts = ContactAlerts(trust: trustStore, routes: routes, diagnostics: diagnostics)
        self.triggerHaptic = triggerHaptic
        self.pairedPeers = trustStore.allPeers()
        guard browseBonjour else { return }
        self.browser = CaffeinateBrowser(onError: { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.inBackground else { return }
                self.diagnostics.record(.discovery, .unavailable, route: .local, reason: .classify(error))
            }
        }) { [weak self] hosts in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.inBackground else { return }
                self.updateDiscovery(hosts)
            }
        }
    }

    func updateDiscovery(_ hosts: [DiscoveredHost]) {
        guard !inBackground else { return }
        let before = discoveredHosts.first { $0.deviceId == activePeerID }?.endpoint
        if discoveredHosts.count != hosts.count {
            diagnostics.record(.discovery, .changed, route: .local, value: hosts.count)
        }
        discoveredHosts = hosts
        if let activePeerID, let nearby = hosts.first(where: { $0.deviceId == activePeerID }),
           nearby.endpoint != before {
            if retrying {
                scheduleRetry(delay: 0)
            } else if let race, race.discovered == nil, race.mode == .automatic || race.mode == .local {
                // Bonjour can finish after reconnect starts. Join the same round
                // instead of waiting for the stale address or restarting a relay.
                race.discovered = nearby.endpoint
                if !race.attempts.values.contains(where: { $0.target.endpoint == nearby.endpoint }) {
                    race.pending.removeAll { $0.endpoint == nearby.endpoint }
                    race.pending.insert(.init(route: .local, endpoint: nearby.endpoint), at: race.pending.startIndex)
                    startNextRoute(race)
                }
            } else {
                scheduleDirectCheck(after: .milliseconds(150))
            }
        }
        attemptAutoConnectIfIdle()
    }

    var localFingerprint: String {
        trustStore.localIdentity().fingerprint
    }

    var connectedPeer: PairedPeer? {
        if case .connected(let peer) = connectionState { return peer }
        return nil
    }

    var reconnectPeer: PairedPeer? {
        switch connectionState {
        case .disconnected, .failed:
            return pairedPeers.first { $0.id == lastReport?.deviceID }
        default:
            return nil
        }
    }

    func startBrowsing() {
        if browser != nil, monitor == nil { diagnostics.record(.discovery, .started, route: .local) }
        browser?.start()
        guard monitor == nil else { return }
        let observer = NWPathMonitor()
        monitor = observer
        observer.pathUpdateHandler = { [weak self, weak observer] path in
            DispatchQueue.main.async {
                guard let self, let observer, self.monitor === observer, !self.inBackground else { return }
                self.updateNetwork(NetworkPath(path))
            }
        }
        observer.start(queue: .global(qos: .utility))
    }

    /// NWPath equality also changes for details unrelated to the active
    /// connection. Only transitions that can affect routing need attention.
    enum NetworkPath {
        case wifi, cellular, wired, other, unavailable, denied

        init(_ path: NWPath) {
            if path.status != .satisfied {
                self = path.unsatisfiedReason == .localNetworkDenied ? .denied : .unavailable
            } else if path.usesInterfaceType(.wifi) { self = .wifi }
            else if path.usesInterfaceType(.wiredEthernet) { self = .wired }
            else if path.usesInterfaceType(.cellular) { self = .cellular }
            else { self = .other }
        }

        var available: Bool { self != .unavailable && self != .denied }
    }

    func updateNetwork(_ path: NetworkPath) {
        guard !inBackground, path != networkPath else { return }
        let previous = networkPath
        networkPath = path
        if path.available {
            diagnostics.record(.network, previous == nil ? .succeeded : .changed)
        } else {
            diagnostics.record(.network, .unavailable, reason: path == .denied ? .denied : .offline)
        }
        guard allowAutoConnect else { return }
        if let race, path == .cellular { startCellularFallback(race) }
        if path == .cellular && !retrying { attemptAutoConnectIfIdle() }
        guard previous != nil else { return }
        if retrying, path.available {
            scheduleRetry(delay: 0)
        } else if connectionState.isConnected {
            checkLiveConnection()
            if path.available && path != .cellular { scheduleDirectCheck(after: .milliseconds(150)) }
        }
    }

    /// A path notification is not evidence of a lost session. Keep the last
    /// authenticated sample and controls live while checking the existing link.
    private func checkLiveConnection() {
        guard let client, let peer = connectedPeer, pathCheck == nil else { return }
        let generation = connectionID
        pathCheck = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.connectionID == generation else { return }
            defer { if self.connectionID == generation { self.pathCheck = nil } }
            // A command or its pending confirmation already exercises this link.
            guard self.canSwitchRoute else { return }
            let command = self.commandID
            do {
                let sample = try await self.authenticatedStatus(client, for: peer,
                    timeout: self.currentRoute == .local ? 2 : 6)
                guard self.connectionID == generation, self.commandID == command else { return }
                self.receive(sample)
            } catch {
                guard self.connectionID == generation, self.commandID == command else { return }
                self.diagnostics.record(.disconnect, .failed, route: self.currentRoute, reason: .classify(error))
                if CaffeinateClient.canTryNextRoute(after: error), self.networkPath?.available == true {
                    self.closeConnection()
                    self.scheduleRetry(delay: 0)
                } else {
                    self.failConnection(error.localizedDescription, recoverable: CaffeinateClient.canTryNextRoute(after: error))
                }
            }
        }
    }

    func handleSceneEnteredBackground() {
        diagnostics.record(.background, .started, route: currentRoute)
        inBackground = true
        monitor?.cancel()
        monitor = nil
        networkPath = nil
        browser?.stop()
        discoveredHosts = []
        // Release the relay channel. A resumed scene always authenticates again.
        closeConnection()
    }

    func handleSceneBecameActive() {
        let wasInBackground = inBackground
        if wasInBackground { diagnostics.record(.foreground, .started) }
        inBackground = false
        startBrowsing()
        if wasInBackground, activePeerID != nil, allowAutoConnect {
            scheduleRetry(delay: 0)
        } else {
            attemptAutoConnectIfIdle()
        }
    }

    /// Use a separate client per attempt. Callbacks already enqueued on the
    /// main queue must not update a newer session, even with the same Mac.
    private func beginConnection(to id: UUID, route: RemoteRoute) -> CaffeinateClient {
        closeConnection()
        activePeerID = id
        allowAutoConnect = true
        status.select(id)
        currentRoute = route
        diagnostics.record(.connection, .started, route: route)
        errorMessage = nil
        connectionState = .connecting
        let client = makeClient(attempt: connectionID)
        self.client = client
        return client
    }

    private func makeClient(attempt: UUID, candidate: Bool = false) -> CaffeinateClient {
        CaffeinateClient(
            clientName: clientName,
            trustStore: trustStore,
            deferReconnectMetadata: candidate,
            callbacks: CaffeinateClientCallbacks(
                onStateChanged: { [weak self] state in
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if let pending = self.race?.attempts[attempt] {
                            if state == .handshaking {
                                self.connectionState = .handshaking
                                self.diagnostics.record(.handshake, .started, route: pending.target.route)
                            }
                            return
                        }
                        if self.directCandidate?.id == attempt {
                            switch state {
                            case .failed, .disconnected: self.directCandidate?.closed = true
                            default: break
                            }
                            return
                        }
                        guard self.connectionID == attempt else { return }
                        self.handleConnectionState(state)
                    }
                },
                onSnapshotReceived: { [weak self] sample in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.connectionID == attempt else { return }
                        self.receive(sample)
                    }
                }
            )
        )
    }

    /// Pairs with a Mac from scanned QR string or pasted `caffeinate://pair?…` URI.
    func pair(rawCode: String, overrideHost: String? = nil, overridePort: UInt16? = nil) async -> Bool {
        guard !inBackground else { return false }
        let host = overrideHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let route: RemoteRoute = host.isEmpty ? .local : .privateNetwork
        diagnostics.record(.pairing, .started, route: route)
        let payload: PairingPayload
        do {
            payload = try PairingPayload.parse(from: rawCode)
        } catch {
            diagnostics.record(.pairing, .failed, route: route, reason: .invalidCode)
            errorMessage = error.localizedDescription
            return false
        }
        if let paired = trustStore.peer(id: payload.serverId), paired.identityPublicKey != payload.serverIdentityPublicKey {
            diagnostics.record(.pairing, .failed, route: route, reason: .identity)
            errorMessage = RemoteRouteError.identity.localizedDescription
            return false
        }
        let targetEndpoint: NWEndpoint?
        if !host.isEmpty {
            guard let port = overridePort ?? payload.portHint,
                  let address = try? PrivateAddress(host: host, port: String(port)),
                  let nwPort = NWEndpoint.Port(rawValue: address.port) else {
                diagnostics.record(.pairing, .failed, route: route, reason: .invalidAddress)
                errorMessage = RemoteRouteError.privateAddress.localizedDescription
                return false
            }
            targetEndpoint = .hostPort(host: NWEndpoint.Host(address.host), port: nwPort)
        } else {
            targetEndpoint = discoveredHosts.first(where: { $0.deviceId == payload.serverId })?.endpoint
        }

        let client = beginConnection(to: payload.serverId, route: route)
        do {
            let peer = try await client.pair(using: payload, endpoint: targetEndpoint)
            guard self.client === client else { return false }
            diagnostics.record(.pairing, .succeeded, route: route)
            pairedPeers = trustStore.allPeers()
            try await synchronize(client, with: peer)
            guard self.client === client else { return false }
            toastMessage = String(localized: "Paired securely with \(peer.name)")
            triggerHaptic(.success)
            return true
        } catch {
            guard self.client === client else { return false }
            diagnostics.record(initialSync ? .sync : .pairing, .failed, route: route, reason: .classify(error))
            failConnection(error.localizedDescription)
            return false
        }
    }

    func connect(to peer: PairedPeer) async {
        guard !inBackground, !Task.isCancelled, let trusted = trustStore.peer(id: peer.id) else { return }
        guard trusted.identityPublicKey == peer.identityPublicKey else {
            diagnostics.record(.connection, .failed, reason: .identity)
            errorMessage = RemoteRouteError.identity.localizedDescription
            return
        }
        closeConnection()
        activePeerID = trusted.id
        allowAutoConnect = true
        status.select(trusted.id)
        let profile: RemoteRoutes
        do {
            profile = try routes.load(trusted)
        } catch {
            diagnostics.record(.routes, .failed, reason: .classify(error))
            failConnection(error.localizedDescription)
            return
        }
        let nearby = discoveredHosts.first { $0.deviceId == trusted.id }?.endpoint
        let targets = profile.targets(discovered: nearby, peer: trusted).filter { allowRelayConnections || $0.route != .relay }
        guard !targets.isEmpty else {
            diagnostics.record(.connection, .unavailable, route: profile.mode, reason: .offline)
            failConnection(RemoteRouteError.unavailable.localizedDescription, recoverable: true)
            return
        }
        errorMessage = nil
        connectionState = .connecting
        let generation = connectionID
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let race = RouteRace(peer: trusted, mode: profile.mode, targets: targets,
                                     discovered: nearby, completion: continuation)
                self.race = race
                startNextRoute(race)
                if networkPath == .cellular { startCellularFallback(race) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.connectionID == generation, self.race != nil else { return }
                self.disconnect()
            }
        }
    }

    /// Only the selected client receives live callbacks. Each in-flight
    /// candidate owns its transport and can only authenticate and read status.
    private final class RouteRace {
        struct Attempt {
            let target: RemoteRoutes.Target
            let client: CaffeinateClient
            let task: Task<Void, Never>
        }

        let peer: PairedPeer
        let mode: RemoteRoute
        static let maximumAttempts = 4
        var discovered: NWEndpoint?
        let started = ContinuousClock.now
        let completion: CheckedContinuation<Void, Never>
        var pending: ArraySlice<RemoteRoutes.Target>
        var attempts: [UUID: Attempt] = [:]
        var stagger: Task<Void, Never>?
        var relayStarted = false

        init(peer: PairedPeer, mode: RemoteRoute, targets: [RemoteRoutes.Target],
             discovered: NWEndpoint?, completion: CheckedContinuation<Void, Never>) {
            self.peer = peer
            self.mode = mode
            self.pending = targets[...]
            self.discovered = discovered
            self.completion = completion
        }
    }

    /// On cellular with no Bonjour match the saved LAN address is often
    /// unreachable. Start the preferred relay alongside direct attempts.
    private func startCellularFallback(_ race: RouteRace) {
        guard race.mode == .automatic, race.discovered == nil, !race.relayStarted,
              race.pending.contains(where: { $0.route == .relay }) else { return }
        while !race.relayStarted && !race.pending.isEmpty && race.attempts.count < RouteRace.maximumAttempts {
            startNextRoute(race)
        }
    }

    private func startNextRoute(_ race: RouteRace) {
        guard self.race === race, race.attempts.count < RouteRace.maximumAttempts, let target = race.pending.popFirst() else { return }
        race.stagger?.cancel()
        let id = UUID()
        let candidate = makeClient(attempt: id, candidate: true)
        diagnostics.record(.connection, .started, route: target.route)
        if target.route == .relay { race.relayStarted = true }
        let task = Task { [weak self, weak race] in
            guard let self, let race, self.race === race, !Task.isCancelled else { return }
            await self.tryRoute(target, client: candidate, id: id, in: race)
        }
        race.attempts[id] = .init(target: target, client: candidate, task: task)
        currentRoute = race.attempts.count == 1 ? target.route : race.mode

        guard !race.pending.isEmpty, race.attempts.count < RouteRace.maximumAttempts else { return }
        let delay = Duration.milliseconds(target.route == .relay ? 600 : 200)
        race.stagger = Task { [weak self, weak race] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let race, !Task.isCancelled else { return }
            self?.startNextRoute(race)
        }
    }

    private func tryRoute(_ target: RemoteRoutes.Target, client candidate: CaffeinateClient,
                          id: UUID, in race: RouteRace) async {
        var syncing = false
        do {
            let peer = race.peer
            let connected: PairedPeer
            if let endpoint = target.endpoint {
                connected = try await candidate.connect(to: peer, endpoint: endpoint,
                                                        rememberEndpoint: target.route == .local)
            } else if let relay = target.relay {
                connected = try await candidate.connect(to: peer, relay: relay)
            } else {
                throw RemoteRouteError.unavailable
            }
            guard self.race === race else { candidate.disconnect(); return }
            guard connected.id == peer.id, connected.identityPublicKey == peer.identityPublicKey else {
                throw RemoteRouteError.identity
            }
            syncing = true
            connectionState = .handshaking
            diagnostics.record(.handshake, .succeeded, route: target.route)
            diagnostics.record(.sync, .started, route: target.route)
            let sample = try await authenticatedStatus(candidate, for: peer)
            guard self.race === race, !inBackground else { return }
            try candidate.acceptReconnect()
            race.attempts[id] = nil
            finishRace()
            connectionID = id
            client = candidate
            currentRoute = target.route
            automatic = race.mode == .automatic
            currentRelayHost = target.relay?.endpoint.host.map { host in
                host + (target.relay?.endpoint.port.map { ":\($0)" } ?? "")
            }
            try acceptStatus(sample, for: connected)
            let elapsed = race.started.duration(to: .now).components
            let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            diagnostics.record(.connection, .succeeded, route: target.route, value: milliseconds)
            let nearby = discoveredHosts.first { $0.deviceId == peer.id }?.endpoint
            scheduleDirectCheck(after: nearby != nil && nearby != race.discovered ? .milliseconds(150) : .seconds(30))
            triggerHaptic(.success)
        } catch {
            if client === candidate { failConnection(error.localizedDescription); return }
            guard self.race === race else { return }
            race.attempts[id] = nil
            candidate.disconnect()
            diagnostics.record(syncing ? .sync : .connection, .failed, route: target.route, reason: .classify(error))
            guard CaffeinateClient.canTryNextRoute(after: error) else {
                // A pin, AEAD, protocol or authorization failure stops the round.
                failConnection(error.localizedDescription)
                return
            }
            if race.attempts.isEmpty && race.pending.isEmpty {
                failConnection(error.localizedDescription, recoverable: true)
            } else if race.attempts.isEmpty || target.route == .relay || !race.relayStarted ||
                        race.attempts.count == RouteRace.maximumAttempts - 1 {
                startNextRoute(race)
            }
        }
    }

    private func finishRace() {
        guard let race else { return }
        self.race = nil
        race.stagger?.cancel()
        for attempt in race.attempts.values {
            attempt.task.cancel()
            attempt.client.disconnect()
            diagnostics.record(.connection, .cancelled, route: attempt.target.route)
        }
        race.attempts.removeAll()
        race.completion.resume()
    }

    // A Mac can become reachable on the same network without an NWPath change.
    // Probe only higher-priority direct routes. Never send a control command to
    // the candidate or let its callbacks affect the live session before handoff.
    private func scheduleDirectCheck(after delay: Duration) {
        guard automatic, !inBackground, let peer = connectedPeer,
              currentRoute == .relay || currentRoute == .privateNetwork,
              directCandidate == nil else { return }
        directRetry?.cancel()
        let id = connectionID
        directRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, id == self.connectionID else { return }
            self.directRetry = nil
            await self.tryDirectRoute(for: peer)
        }
    }

    private var canSwitchRoute: Bool {
        !inBackground && !isSendingCommand && !lockPending && pendingDisplay == nil && mounting.isEmpty
    }

    private func tryDirectRoute(for peer: PairedPeer) async {
        guard let trusted = trustStore.peer(id: peer.id), trusted.identityPublicKey == peer.identityPublicKey,
              let profile = try? routes.load(trusted), profile.mode == .automatic else { return }
        guard canSwitchRoute else { scheduleDirectCheck(after: .seconds(2)); return }
        let nearby = discoveredHosts.first { $0.deviceId == peer.id }?.endpoint
        for target in profile.targets(discovered: nearby, peer: trusted) {
            guard let endpoint = target.endpoint, target.route != currentRoute else { break }
            let attempt = UUID()
            let candidate = makeClient(attempt: attempt, candidate: true)
            directCandidate = (attempt, candidate, false)
            do {
                let verified = try await candidate.connect(to: trusted, endpoint: endpoint,
                                                            rememberEndpoint: target.route == .local)
                guard directCandidate?.client === candidate else { candidate.disconnect(); return }
                guard canSwitchRoute else {
                    directCandidate = nil
                    candidate.disconnect()
                    scheduleDirectCheck(after: .seconds(2))
                    return
                }
                // Keep the working connection available until this exact Mac
                // has answered a read-only status request on the new channel.
                let command = commandID
                let sample = try await authenticatedStatus(candidate, for: verified)
                guard let pending = directCandidate, pending.client === candidate else { candidate.disconnect(); return }
                guard !pending.closed, canSwitchRoute, connectedPeer?.id == peer.id, command == commandID,
                      snapshot.map({ $0.timestamp <= sample.timestamp }) ?? true else {
                    directCandidate = nil
                    candidate.disconnect()
                    scheduleDirectCheck(after: .seconds(2))
                    return
                }
                try candidate.acceptReconnect()
                directCandidate = nil
                closeConnection()
                connectionID = attempt
                client = candidate
                currentRoute = target.route
                automatic = true
                diagnostics.record(.connection, .changed, route: target.route)
                try acceptStatus(sample, for: verified)
                scheduleDirectCheck(after: .seconds(30))
                return
            } catch {
                if client === candidate {
                    failConnection(error.localizedDescription, recoverable: CaffeinateClient.canTryNextRoute(after: error))
                    return
                }
                guard directCandidate?.client === candidate else { return }
                directCandidate = nil
                candidate.disconnect()
                guard CaffeinateClient.canTryNextRoute(after: error) else {
                    diagnostics.record(.connection, .failed, route: target.route, reason: .classify(error))
                    return
                }
            }
        }
        scheduleDirectCheck(after: .seconds(30))
    }

    /// Ignore unsolicited snapshots during setup. Only the current connection's
    /// explicit status response can make controls live, including after fallback.
    private func synchronize(_ client: CaffeinateClient, with peer: PairedPeer) async throws {
        initialSync = true
        diagnostics.record(.handshake, .succeeded, route: currentRoute)
        diagnostics.record(.sync, .started, route: currentRoute)
        connectionState = .handshaking
        let sample = try await authenticatedStatus(client, for: peer)
        guard self.client === client, !inBackground else { return }
        try acceptStatus(sample, for: peer)
    }

    private func authenticatedStatus(_ client: CaffeinateClient, for peer: PairedPeer,
                                     timeout: TimeInterval = 8) async throws -> MacPowerSnapshot {
        let result = try await client.sendCommand(.getStatus, timeoutSeconds: timeout)
        guard result.ok, result.snapshot.deviceId == peer.id,
              trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
            throw RemoteRouteError.identity
        }
        return result.snapshot
    }

    private func acceptStatus(_ sample: MacPowerSnapshot, for peer: PairedPeer) throws {
        status.connect(peer.id)
        guard let ticket = status.beginRefresh() else { throw RemoteRouteError.identity }
        status.finishRefresh(ticket, with: sample)
        initialSync = false
        retryDelay = 1
        pairedPeers = trustStore.allPeers()
        connectionState = .connected(peer: peer)
        diagnostics.record(.sync, .succeeded, route: currentRoute)
        errorMessage = nil
        requestHostedRelayIfNeeded(for: peer)
    }

    // Only a direct session that has answered our status request may enroll.
    // Setup is optional. A failed or unsupported request leaves the direct
    // connection usable and can be retried on the next authenticated visit.
    private func requestHostedRelayIfNeeded(for peer: PairedPeer) {
        guard let client, currentRoute == .local || currentRoute == .privateNetwork else { return }
        let attempt = connectionID
        hostedSetup?.cancel()
        hostedSetup = Task { [weak self, routes] in
            do {
                guard !Task.isCancelled, try routes.canRequestHostedRelay(for: peer),
                      let relay = try await client.requestHostedRelay(),
                      !Task.isCancelled, let self, self.connectionID == attempt, self.client === client,
                      self.connectedPeer?.id == peer.id, !self.inBackground,
                      self.trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else { return }
                try routes.installHostedRelay(relay, for: peer)
                self.diagnostics.record(.routes, .changed, route: .relay)
            } catch {
                guard !Task.isCancelled, let self, self.connectionID == attempt else { return }
                self.diagnostics.record(.routes, .failed, route: .relay, reason: .classify(error))
            }
        }
    }

    /// An explicit switch, cancellation or unpair clears the in-memory report.
    func disconnect() {
        diagnostics.record(.disconnect, .cancelled, route: currentRoute)
        closeConnection()
        activePeerID = nil
        allowAutoConnect = false
        status = RemoteStatus()
        errorMessage = nil
    }

    func removePeer(_ peer: PairedPeer) {
        guard trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else { return }
        if activePeerID == peer.id || lastReport?.deviceID == peer.id {
            disconnect()
        }
        do { try routes.remove(peer) }
        catch {
            diagnostics.record(.unpair, .failed, reason: .storage)
            errorMessage = error.localizedDescription
            return
        }
        contactAlerts.routeChanged(peer, to: nil)
        trustStore.removePeer(id: peer.id)
        if trustStore.hasUnsavedRevocations {
            diagnostics.record(.unpair, .failed, reason: .storage)
        } else {
            diagnostics.record(.unpair, .succeeded)
        }
        pairedPeers = trustStore.allPeers()
    }

    func isPeerDiscovered(_ peer: PairedPeer) -> Bool {
        discoveredHosts.contains(where: { $0.deviceId == peer.id })
    }

    /// Only filter the pairing list. The complete Bonjour results still drive
    /// LAN reachability and automatic handoff for already trusted Macs.
    var unpairedHosts: [DiscoveredHost] {
        var knownIDs = Set(pairedPeers.map(\.id))
        var rowIDs = Set<String>()
        return discoveredHosts.filter { host in
            if let id = host.deviceId {
                guard knownIDs.insert(id).inserted else { return false }
            } else if let fingerprint = host.fingerprint,
                      pairedPeers.contains(where: { $0.fingerprint == fingerprint }) {
                // A partial TXT record is only a display hint, never a trust decision.
                return false
            }
            return rowIDs.insert(host.id).inserted
        }
    }

    // MARK: - Encrypted Remote Commands

    func refreshStatus() async {
        guard !inBackground, !isSendingCommand, !lockPending, let client, connectionState.isConnected,
              let refresh = status.beginRefresh() else { return }
        commandID = UUID()
        let id = commandID
        diagnostics.record(.refresh, .started, route: currentRoute)
        isSendingCommand = true
        toastMessage = nil
        defer { if commandID == id { isSendingCommand = false } }
        do {
            let result = try await client.sendCommand(.getStatus)
            guard commandID == id else { return }
            guard result.ok, connectedPeer?.id == result.snapshot.deviceId else {
                diagnostics.record(.refresh, .failed, route: currentRoute, reason: .remoteRejected)
                failConnection(String(localized: "The Mac declined the request."))
                return
            }
            status.finishRefresh(refresh, with: result.snapshot)
            finishDisplayUpdates()
            diagnostics.record(.refresh, .succeeded, route: currentRoute)
            errorMessage = nil
        } catch {
            guard commandID == id else { return }
            diagnostics.record(.refresh, .failed, route: currentRoute, reason: .classify(error))
            failConnection(error.localizedDescription, recoverable: CaffeinateClient.canTryNextRoute(after: error))
        }
    }

    func setAwake(on target: UUID, mode: AwakeMode, duration: AwakeDuration? = nil, strategy: ClamshellStrategy? = nil) async {
        await send(
            .setAwake(mode: mode, duration: duration, strategy: strategy), on: target,
            successToast: String(localized: "Switched to \(mode.displayName)")
        )
    }

    func lockMacScreen(on target: UUID) async {
        await send(.lockScreen, on: target)
    }

    var hasRecentDisplayReport: Bool { status.hasRecentDisplayReport() }

    func displayRequest(for display: WorkDisplayStatus, in sample: MacPowerSnapshot) -> RemoteStatus.WorkDisplayRequest? {
        guard !inBackground, !isSendingCommand, connectedPeer?.id == sample.deviceId,
              let request = status.displayRequest(for: display.id), request.target == sample.deviceId,
              request.revision == sample.workDisplayRevision else { return nil }
        return request
    }

    func setWorkDisplay(_ request: RemoteStatus.WorkDisplayRequest) async {
        await send(.setWorkDisplay(id: request.id, mounted: request.mounted, revision: request.revision),
                   on: request.target, displayRequest: request)
    }

    func setAutoRevertOnBattery(_ enabled: Bool, on target: UUID) async {
        await send(
            .setAutoRevertOnBattery(enabled), on: target,
            successToast: enabled ? String(localized: "Battery protection enabled") : String(localized: "Battery protection disabled")
        )
    }

    private func send(_ command: RemoteCommand, on target: UUID, successToast: String? = nil,
                      displayRequest: RemoteStatus.WorkDisplayRequest? = nil) async {
        let event = command.diagnosticEvent
        guard connectedPeer?.id == target else { return }
        guard !inBackground, let client, snapshot?.deviceId == target else {
            diagnostics.record(event, .unavailable, route: currentRoute, reason: .closed)
            errorMessage = String(localized: "Not connected to a Mac.")
            return
        }
        guard !isSendingCommand, !lockPending else {
            diagnostics.record(event, .unavailable, route: currentRoute, reason: .busy)
            return
        }
        if let displayRequest {
            guard let peer = connectedPeer, trustStore.peer(id: target)?.identityPublicKey == peer.identityPublicKey,
                  status.beginDisplayRequest(displayRequest) else {
                diagnostics.record(event, .failed, route: currentRoute, reason: .stale)
                errorMessage = String(localized: "Display status changed. Refresh before trying again.")
                return
            }
        }
        if command == .lockScreen, !status.beginLock() { return }
        diagnostics.record(event, .started, route: currentRoute)
        if event == .awake || event == .battery { pendingChange = event }
        commandID = UUID()
        let id = commandID
        isSendingCommand = true
        toastMessage = nil
        errorMessage = nil
        defer { if commandID == id { isSendingCommand = false } }

        do {
            let result = try await client.sendCommand(command)
            guard commandID == id else { return }
            guard result.snapshot.deviceId == target else {
                diagnostics.record(.connection, .failed, route: currentRoute, reason: .identity)
                failConnection(String(localized: "The Mac declined the request."))
                return
            }
            pendingChange = nil
            if !result.ok, command == .lockScreen { status.endPendingLock(rejected: true) }
            receive(result.snapshot)
            if displayRequest != nil { status.endDisplayRequest() }
            guard result.ok else {
                diagnostics.record(event, .failed, route: currentRoute, reason: .remoteRejected)
                errorMessage = displayRequest == nil
                    ? String(localized: "The Mac declined the request.")
                    : String(localized: "The Mac declined the display change. Review the current status.")
                triggerHaptic(.error)
                return
            }
            if command == .lockScreen {
                if lockPending {
                    diagnostics.record(.lock, .pending, route: currentRoute)
                    confirmationTimeout?.cancel()
                    confirmationTimeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        guard self?.commandID == id else { return }
                        self?.markLockUnknown(reason: .timeout)
                    }
                }
            } else if let displayRequest {
                let display = status.snapshot?.workDisplays?.first { $0.id == displayRequest.id }
                let outcome = PhoneDiagnostics.Outcome.displayResult(display, mounting: displayRequest.mounted)
                diagnostics.record(.display, outcome, route: currentRoute)
                if outcome == .pending { mounting.insert(displayRequest.id) }
                if display?.state == .failed {
                    errorMessage = String(localized: "The display could not connect. Check it on your Mac.")
                    triggerHaptic(.error)
                } else {
                    toastMessage = String(localized: "The Mac accepted the display request.")
                    triggerHaptic(.success)
                }
            } else if let successToast {
                diagnostics.record(event, .succeeded, route: currentRoute)
                toastMessage = successToast
                triggerHaptic(.success)
            }
        } catch {
            guard commandID == id else { return }
            if command == .lockScreen {
                markLockUnknown(reason: .classify(error))
            } else if displayRequest != nil {
                diagnostics.record(event, .unknown, route: currentRoute, reason: .classify(error))
                status.invalidateDisplayRequest()
                triggerHaptic(.warning)
            } else {
                pendingChange = nil
                diagnostics.record(event, .unknown, route: currentRoute, reason: .classify(error))
                errorMessage = error.localizedDescription
                triggerHaptic(.error)
            }
            // A timeout can leave a stalled link open. The next session only
            // refreshes status, even when the command may already have run.
            if CaffeinateClient.canTryNextRoute(after: error) {
                failConnection(error.localizedDescription, recoverable: true)
            }
        }
    }

    private func receive(_ sample: MacPowerSnapshot) {
        guard !inBackground, connectedPeer?.id == sample.deviceId else { return }
        let previous = status.lock
        status.receive(sample)
        finishDisplayUpdates()
        if previous == .pending && status.lock == .confirmed {
            diagnostics.record(.lock, .succeeded, route: currentRoute)
            confirmationTimeout?.cancel()
            toastMessage = String(localized: "Mac locked")
            triggerHaptic(.success)
        } else if previous == .confirmed && status.lock == .idle {
            toastMessage = nil
        }
    }

    private func finishDisplayUpdates() {
        guard !mounting.isEmpty, let snapshot else { return }
        for id in mounting {
            let display = snapshot.workDisplays?.first { $0.id == id }
            let outcome = PhoneDiagnostics.Outcome.displayResult(display, mounting: true)
            if outcome != .pending {
                diagnostics.record(.display, outcome, route: currentRoute)
                mounting.remove(id)
            }
        }
    }

    private func markLockUnknown(reason: PhoneDiagnostics.Reason = .closed) {
        guard lockPending else { return }
        diagnostics.record(.lock, .unknown, route: currentRoute, reason: reason)
        status.endPendingLock()
        errorMessage = String(localized: "Lock status unknown. Check your Mac.")
        triggerHaptic(.warning)
    }

    private func invalidateCommands() {
        commandID = UUID()
        confirmationTimeout?.cancel()
        isSendingCommand = false
        toastMessage = nil
        if let pendingChange {
            diagnostics.record(pendingChange, .unknown, route: currentRoute, reason: .closed)
            self.pendingChange = nil
        }
        if pendingDisplay != nil || !mounting.isEmpty {
            diagnostics.record(.display, .unknown, route: currentRoute, reason: .closed)
            mounting.removeAll()
        }
        markLockUnknown()
    }

    private func closeConnection() {
        connectionID = UUID()
        finishRace()
        pathCheck?.cancel()
        pathCheck = nil
        hostedSetup?.cancel()
        hostedSetup = nil
        directRetry?.cancel()
        directRetry = nil
        directCandidate?.client.disconnect()
        directCandidate = nil
        automatic = false
        currentRelayHost = nil
        retry?.cancel()
        retry = nil
        retrying = false
        initialSync = false
        client?.disconnect()
        client = nil
        invalidateCommands()
        currentRoute = nil
        status.disconnect()
        connectionState = .disconnected
    }

    private func failConnection(_ message: String, recoverable: Bool = false) {
        closeConnection()
        connectionState = .failed(message)
        allowAutoConnect = recoverable
        errorMessage = message
        if recoverable {
            scheduleRetry(delay: retryDelay)
            retryDelay = min(60, retryDelay * 2)
        }
    }

    private func scheduleRetry(delay: Int) {
        guard allowAutoConnect, !inBackground, let target = activePeerID,
              let peer = trustStore.peer(id: target) else { return }
        retry?.cancel()
        retrying = true
        diagnostics.record(.retry, .pending, value: delay)
        let id = connectionID
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.connectionID == id, self.allowAutoConnect, !self.inBackground else { return }
            self.retry = nil
            self.retrying = false
            await self.connect(to: peer)
        }
    }

    private func handleConnectionState(_ state: ClientConnectionState) {
        // Before authentication the thrown error classifies a failed attempt.
        switch state {
        case .connected:
            break
        case .connecting, .handshaking:
            if !connectionState.isConnected, !initialSync {
                if state == .handshaking { diagnostics.record(.handshake, .started, route: currentRoute) }
                connectionState = state
            }
        case .failed(let message):
            if connectionState.isConnected || initialSync {
                diagnostics.record(.disconnect, .failed, route: currentRoute, reason: .transport)
                failConnection(message)
            }
        case .disconnected:
            if connectionState.isConnected || initialSync {
                diagnostics.record(.disconnect, .failed, route: currentRoute, reason: .closed)
                failConnection(CaffeinateClientError.connectionClosed.localizedDescription, recoverable: true)
            }
        }
    }

    private func attemptAutoConnectIfIdle() {
        guard case .disconnected = connectionState, allowAutoConnect, !retrying, !inBackground else { return }
        // With multiple workstations, discovery order is not a user choice.
        guard activePeerID != nil || pairedPeers.count == 1 else { return }
        guard let peer = pairedPeers.first(where: { activePeerID == nil || activePeerID == $0.id }) else { return }
        if !isPeerDiscovered(peer) {
            // On cellular there may never be a Bonjour announcement, even
            // though this Mac has a usable route and is the only selection.
            guard networkPath == .cellular, allowRelayConnections, let profile = try? routes.load(peer),
                  profile.mode == .automatic || profile.mode == .relay, profile.relay != nil else { return }
        }
        let id = connectionID
        Task { [weak self] in
            guard let self, id == self.connectionID else { return }
            await self.connect(to: peer)
        }
    }

}
