import Foundation
import Network

/// Handler invoked on the macOS host whenever an authenticated iOS client sends a `RemoteCommand`.
public typealias RemoteCommandHandler = @Sendable (RemoteCommand, PairedPeer) async -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot)

/// A relay registration is independent of the direct TCP listener.
public enum RelayState: Equatable, Sendable {
    case disabled, connecting, waiting, connected, retrying, failed(RelayError)
}

public struct CaffeinateServerCallbacks: Sendable {
    public var onRelayStateChanged: @Sendable (UUID, RelayState) -> Void
    /// Paired device ID, local route ID and state for that registration.
    public var onRelayRouteStateChanged: @Sendable (UUID, UUID, RelayState) -> Void
    public var onListeningPortChanged: @Sendable (UInt16?) -> Void
    public var onConnectedPeersChanged: @Sendable ([PairedPeer]) -> Void
    public var onPeerPaired: @Sendable (PairedPeer) -> Void
    public var onServerError: @Sendable (String) -> Void
    /// Called only for an explicit request from a pinned peer over direct TCP.
    public var hostedRelay: @Sendable (PairedPeer) async -> RelayConfiguration?

    public init(
        onListeningPortChanged: @escaping @Sendable (UInt16?) -> Void = { _ in },
        onConnectedPeersChanged: @escaping @Sendable ([PairedPeer]) -> Void = { _ in },
        onPeerPaired: @escaping @Sendable (PairedPeer) -> Void = { _ in },
        onServerError: @escaping @Sendable (String) -> Void = { _ in },
        onRelayStateChanged: @escaping @Sendable (UUID, RelayState) -> Void = { _, _ in },
        onRelayRouteStateChanged: @escaping @Sendable (UUID, UUID, RelayState) -> Void = { _, _, _ in },
        hostedRelay: @escaping @Sendable (PairedPeer) async -> RelayConfiguration? = { _ in nil }
    ) {
        self.onListeningPortChanged = onListeningPortChanged
        self.onConnectedPeersChanged = onConnectedPeersChanged
        self.onPeerPaired = onPeerPaired
        self.onServerError = onServerError
        self.onRelayStateChanged = onRelayStateChanged
        self.onRelayRouteStateChanged = onRelayRouteStateChanged
        self.hostedRelay = hostedRelay
    }
}

/// Direct TCP + Bonjour and outbound relay sessions hosted by the macOS app.
/// Every accepted connection must complete mutual Ed25519 + X25519 E2EE authentication before
/// any application `WireMessage` is accepted or transmitted.
public final class CaffeinateServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.caffeinate.lan.server", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let serverName: String
    private let trustStore: TrustStore
    private let commandHandler: RemoteCommandHandler
    private let snapshotProvider: @Sendable () async -> MacPowerSnapshot
    private let callbacks: CaffeinateServerCallbacks

    private var listener: NWListener?
    private var activePairingSession: ActivePairingSession?
    private var sessions: [UUID: ServerClientSession] = [:]
    private var listeningPort: UInt16?
    private let requestedPort: UInt16?
    private var hosts: [UUID: [UUID: RelayHost]] = [:] // peer ID → route ID → registration

    // A registered socket is dedicated to one paired device. Each new channel
    // gets a fresh handshake machine and a new connection generation.
    private final class RelayHost: @unchecked Sendable {
        let routeID: UUID
        let configuration: RelayConfiguration
        let peer: PairedPeer
        var session: UUID?
        var retries = 0
        var state: RelayState = .connecting

        init(routeID: UUID, configuration: RelayConfiguration, peer: PairedPeer) {
            self.routeID = routeID
            self.configuration = configuration
            self.peer = peer
        }
    }
    private let advertiseBonjour: Bool

    public init(
        serverName: String,
        trustStore: TrustStore,
        port: UInt16? = nil,
        advertiseBonjour: Bool = true,
        snapshotProvider: @escaping @Sendable () async -> MacPowerSnapshot,
        commandHandler: @escaping RemoteCommandHandler,
        callbacks: CaffeinateServerCallbacks = CaffeinateServerCallbacks()
    ) {
        self.serverName = serverName
        self.trustStore = trustStore
        self.requestedPort = port
        self.advertiseBonjour = advertiseBonjour
        self.snapshotProvider = snapshotProvider
        self.commandHandler = commandHandler
        self.callbacks = callbacks
        queue.setSpecific(key: queueKey, value: true)
    }

    /// Callbacks can query or revoke a peer while already running on this queue.
    private func onServerQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
        return try queue.sync(execute: body)
    }

    public var identity: DeviceIdentity {
        trustStore.localIdentity()
    }

    public var currentPort: UInt16? {
        onServerQueue { listeningPort }
    }

    public var connectedPeers: [PairedPeer] {
        onServerQueue {
            uniquePeers
        }
    }

    public func start(portOverride: UInt16? = nil, loopbackOnly: Bool = false) throws {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if loopbackOnly {
            let port = NWEndpoint.Port(rawValue: portOverride ?? requestedPort ?? 0) ?? .any
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            nwListener = try NWListener(using: params)
        } else if let port = portOverride ?? requestedPort, let nwPort = NWEndpoint.Port(rawValue: port) {
            nwListener = try NWListener(using: params, on: nwPort)
        } else {
            nwListener = try NWListener(using: params)
        }

        if advertiseBonjour && !loopbackOnly {
            let id = trustStore.localIdentity()
            var txt = NWTXTRecord()
            txt[LANConstants.txtDeviceIdKey] = id.deviceId.uuidString
            txt[LANConstants.txtFingerprintKey] = id.fingerprint
            txt[LANConstants.txtVersionKey] = String(E2EEHandshakeCrypto.protocolVersion)
            txt[LANConstants.txtNameKey] = serverName
            nwListener.service = NWListener.Service(
                name: serverName,
                type: LANConstants.bonjourServiceType,
                domain: LANConstants.bonjourDomain,
                txtRecord: txt
            )
        }

        nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
            guard let self, let nwListener, self.listener === nwListener else { return }
            switch state {
            case .ready:
                let port = nwListener.port?.rawValue
                self.listeningPort = port
                self.callbacks.onListeningPortChanged(port)
            case .failed(let error):
                self.listeningPort = nil
                self.callbacks.onListeningPortChanged(nil)
                self.callbacks.onServerError(String(localized: "Couldn’t start the local network listener. \(error.localizedDescription)", bundle: .module))
            case .cancelled:
                self.listeningPort = nil
                self.callbacks.onListeningPortChanged(nil)
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self, weak nwListener] connection in
            guard let self, let nwListener, self.listener === nwListener else {
                connection.cancel()
                return
            }
            self.accept(TCPLink(connection), host: nil)
        }

        onServerQueue {
            self.listener?.cancel()
            self.listeningPort = nil
            self.listener = nwListener
            nwListener.start(queue: queue)
        }
    }

    /// Stop Bonjour and TCP, leaving independent outbound relay routes alone.
    public func stopListening() {
        onServerQueue {
            listener?.cancel()
            listener = nil
            listeningPort = nil
            activePairingSession = nil
            for session in sessions.values where session.relayPeer == nil { session.close() }
        }
        callbacks.onListeningPortChanged(nil)
    }

    /// Compatibility path: the single route uses the peer ID and can be
    /// explicitly re-registered by applying its configuration again.
    public func configureRelay(_ configuration: RelayConfiguration?, for peerID: UUID) throws {
        let routes = configuration.map { [RelayRoute(id: peerID, configuration: $0)] } ?? []
        try apply(routes, for: peerID, reconnect: peerID)
    }

    /// Apply the entire list for one paired device. Editing, reordering or
    /// disabling one route leaves every other session and retry timer intact.
    public func configureRelays(_ routes: [RelayRoute], for peerID: UUID) throws {
        try apply(routes, for: peerID, reconnect: nil)
    }

    public func retryRelay(_ routeID: UUID, for peerID: UUID) throws {
        try onServerQueue {
            guard let previous = hosts[peerID], previous[routeID] != nil else {
                throw RelayError.invalidConfiguration
            }
            let routes = previous.values.map { RelayRoute(id: $0.routeID, configuration: $0.configuration) }
            try apply(routes, for: peerID, reconnect: routeID)
        }
    }

    private func apply(_ routes: [RelayRoute], for peerID: UUID, reconnect: UUID?) throws {
        try onServerQueue {
            guard Set(routes.map(\.id)).count == routes.count,
                  Set(routes.map { $0.configuration.endpointKey }).count == routes.count else {
                throw RelayError.invalidConfiguration
            }
            let previous = hosts[peerID] ?? [:]
            let enabled = routes.filter(\.enabled)
            guard !enabled.isEmpty else {
                removeRegistrations(for: peerID)
                return
            }
            guard let peer = trustStore.peer(id: peerID) else {
                if !previous.isEmpty { removeRegistrations(for: peerID) }
                throw CaffeinateCryptoError.unauthorizedPeer
            }
            guard previous.values.allSatisfy({ $0.peer.identityPublicKey == peer.identityPublicKey }) else {
                removeRegistrations(for: peerID)
                throw CaffeinateCryptoError.identityKeyMismatch
            }
            var next: [UUID: RelayHost] = [:]
            for route in enabled {
                if let host = previous[route.id], route.id != reconnect, host.configuration == route.configuration {
                    next[route.id] = host
                } else {
                    next[route.id] = RelayHost(routeID: route.id, configuration: route.configuration, peer: peer)
                }
            }
            // Detach old generations before close() can schedule another retry.
            hosts[peerID] = next
            for (id, host) in previous where next[id] !== host {
                if let session = host.session { sessions[session]?.close() }
                if next[id] == nil { callbacks.onRelayRouteStateChanged(peerID, id, .disabled) }
            }
            let added = next.values.filter { previous[$0.routeID] !== $0 }
            for host in added { register(host) }
            if added.isEmpty && previous.count != next.count { notifyPeerState(peerID) }
        }
    }

    private func removeRegistrations(for peerID: UUID) {
        if let previous = hosts.removeValue(forKey: peerID) {
            for (id, host) in previous {
                if let session = host.session { sessions[session]?.close() }
                callbacks.onRelayRouteStateChanged(peerID, id, .disabled)
            }
        }
        notifyPeerState(peerID)
    }

    private func notifyPeerState(_ peerID: UUID) {
        let states = hosts[peerID]?.values.map(\.state) ?? []
        let active = [RelayState.connected, .waiting, .connecting, .retrying].first { states.contains($0) }
        callbacks.onRelayStateChanged(peerID, active ?? states.first ?? .disabled)
    }

    private func current(_ host: RelayHost) -> Bool {
        hosts[host.peer.id]?[host.routeID] === host
    }

    private func state(_ host: RelayHost, _ next: RelayState) {
        guard current(host) else { return }
        host.state = next
        callbacks.onRelayRouteStateChanged(host.peer.id, host.routeID, next)
        notifyPeerState(host.peer.id)
    }

    private func register(_ host: RelayHost) {
        let id = host.peer.id
        guard current(host), trustStore.peer(id: id)?.identityPublicKey == host.peer.identityPublicKey else { return }
        let link = RelayLink(configuration: host.configuration, host: true) { [weak self, weak host] in
            guard let self, let host else { return }
            self.state(host, .waiting)
        }
        state(host, .connecting)
        guard current(host) else { return } // A callback may have revoked this peer.
        accept(link, host: host)
    }

    private func ended(_ host: RelayHost, error: (any Error)?) {
        guard current(host) else { return }
        host.session = nil
        if let reason = error as? RelayError, reason == .rejected || reason == .invalidConfiguration || reason == .protocolViolation {
            state(host, .failed(reason))
            return
        }
        let delay = min(30, 1 << min(host.retries, 5))
        host.retries = min(host.retries + 1, 5)
        state(host, .retrying)
        queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, weak host] in
            guard let self, let host else { return }
            self.register(host)
        }
    }

    public func stop() {
        onServerQueue {
            listener?.cancel()
            listener = nil
            listeningPort = nil
            activePairingSession = nil
            for peerID in Array(hosts.keys) { removeRegistrations(for: peerID) }
            for session in sessions.values {
                session.close()
            }
            sessions.removeAll()
        }
        callbacks.onListeningPortChanged(nil)
        callbacks.onConnectedPeersChanged([])
    }

    /// Generates a fresh time-limited one-time QR pairing payload.
    public func beginPairingSession(ttl: TimeInterval = 300) -> PairingPayload {
        let session = ActivePairingSession(ttl: ttl)
        let port: UInt16? = onServerQueue {
            self.activePairingSession = session
            return self.listeningPort
        }
        let id = trustStore.localIdentity()
        return PairingPayload(
            version: E2EEHandshakeCrypto.protocolVersion,
            serverId: id.deviceId,
            serverName: serverName,
            serverIdentityPublicKey: id.publicKeyData,
            pairingSecret: session.secret,
            hostHint: LocalNetworkAddress.primaryLANIPv4(),
            portHint: port,
            expiresAt: session.expiresAt
        )
    }

    public func cancelPairingSession() {
        queue.async { [weak self] in
            self?.activePairingSession = nil
        }
    }

    /// Revokes trust for a paired iOS device and immediately drops any active connections from it.
    public func revokePeer(id: UUID) {
        // Serialize with handshakes so a pending reconnect cannot restore a
        // trust record after the user removes it. close() removes the session.
        onServerQueue {
            trustStore.removePeer(id: id)
            if hosts[id] != nil { removeRegistrations(for: id) }
            for session in sessions.values where session.clientID == id {
                session.close()
            }
        }
    }

    /// Pushes a live `MacPowerSnapshot` over E2EE to every currently authenticated iOS client.
    public func broadcastStatus(_ snapshot: MacPowerSnapshot) {
        queue.async { [weak self] in
            guard let self else { return }
            let message = WireMessage.statusUpdate(snapshot)
            for session in self.sessions.values where session.isAuthenticated {
                session.sendEncrypted(message)
            }
        }
    }

    // MARK: - Internal Connection Lifecycle

    private func accept(_ connection: any FrameLink, host: RelayHost?) {
        let sessionId = UUID()
        host?.session = sessionId
        let relayPeer = host?.peer
        let handshake = ServerHandshakeMachine(
            localIdentity: trustStore.localIdentity(),
            serverName: serverName,
            trustStore: trustStore,
            pairingProvider: { [weak self] in
                relayPeer == nil ? self?.activePairingSession : nil
            },
            onPairingConsumed: { [weak self] peer in
                guard let self else { return }
                self.activePairingSession = nil
                self.callbacks.onPeerPaired(peer)
            }
        )

        let session = ServerClientSession(
            sessionId: sessionId,
            relayPeer: relayPeer,
            trustStore: trustStore,
            hostedRelay: callbacks.hostedRelay,
            connection: connection,
            queue: queue,
            handshake: handshake,
            commandHandler: commandHandler,
            snapshotProvider: snapshotProvider,
            onAuthenticated: { [weak self, weak host] _ in
                if let host {
                    host.retries = 0
                    self?.state(host, .connected)
                }
                self?.notifyConnectedPeers()
            },
            onClosed: { [weak self, weak host] closedId, error in
                guard let self else { return }
                self.sessions.removeValue(forKey: closedId)
                if let host, host.session == closedId { self.ended(host, error: error) }
                self.notifyConnectedPeers()
            }
        )

        sessions[sessionId] = session
        session.start()
    }

    private var uniquePeers: [PairedPeer] {
        var seen = Set<UUID>()
        return sessions.values.compactMap(\.authenticatedPeer).filter { seen.insert($0.id).inserted }
    }

    private func notifyConnectedPeers() {
        let peers = uniquePeers
        callbacks.onConnectedPeersChanged(peers)
    }
}

// MARK: - Per-Client Server Session

private final class ServerClientSession: @unchecked Sendable {
    let sessionId: UUID
    let relayPeer: PairedPeer?
    private let trustStore: TrustStore
    private let hostedRelay: @Sendable (PairedPeer) async -> RelayConfiguration?
    private var hostedRelayAdvertised = false
    private let connection: any FrameLink
    private let queue: DispatchQueue
    private let handshake: ServerHandshakeMachine
    private let commandHandler: RemoteCommandHandler
    private let snapshotProvider: @Sendable () async -> MacPowerSnapshot
    private let onAuthenticated: @Sendable (PairedPeer) -> Void
    private let onClosed: @Sendable (UUID, (any Error)?) -> Void

    private var cipher: E2EERecordCipher?
    private(set) var clientID: UUID?
    private(set) var authenticatedPeer: PairedPeer?
    private var isClosed = false
    private var rejecting = false
    private var handshakeTimeout: DispatchWorkItem?
    private var commands: [UUID: Task<Void, Never>] = [:]

    var isAuthenticated: Bool {
        cipher != nil && authenticatedPeer != nil
    }

    init(
        sessionId: UUID,
        relayPeer: PairedPeer?,
        trustStore: TrustStore,
        hostedRelay: @escaping @Sendable (PairedPeer) async -> RelayConfiguration?,
        connection: any FrameLink,
        queue: DispatchQueue,
        handshake: ServerHandshakeMachine,
        commandHandler: @escaping RemoteCommandHandler,
        snapshotProvider: @escaping @Sendable () async -> MacPowerSnapshot,
        onAuthenticated: @escaping @Sendable (PairedPeer) -> Void,
        onClosed: @escaping @Sendable (UUID, (any Error)?) -> Void
    ) {
        self.sessionId = sessionId
        self.relayPeer = relayPeer
        self.trustStore = trustStore
        self.hostedRelay = hostedRelay
        self.connection = connection
        self.queue = queue
        self.handshake = handshake
        self.commandHandler = commandHandler
        self.snapshotProvider = snapshotProvider
        self.onAuthenticated = onAuthenticated
        self.onClosed = onClosed
    }

    func start() {
        connection.start(on: queue, ready: { [weak self] in
            guard let self, !self.isClosed else { return }
            self.armTimeout()
            self.readNextFrame()
        }, closed: { [weak self] error in self?.close(error) })
        if relayPeer == nil { armTimeout() }
    }

    private func armTimeout() {
        guard handshakeTimeout == nil else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.isAuthenticated else { return }
            self.close()
        }
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    func close(_ error: (any Error)? = nil) {
        guard !isClosed else { return }
        isClosed = true
        for command in commands.values { command.cancel() }
        commands.removeAll()
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        connection.cancel()
        onClosed(sessionId, error)
    }

    func sendEncrypted(_ message: WireMessage) {
        guard !isClosed, let cipher else { return }
        do {
            let json = try WireFraming.makeJSONEncoder().encode(message)
            let sealed = try cipher.seal(json)
            let frame = try WireFraming.encodeFrame(type: .encryptedApp, payload: sealed)
            connection.send(frame) {}
        } catch {
            close()
        }
    }

    private func sendHandshake(_ message: HandshakeMessage, closeAfterSend: Bool = false) {
        guard !isClosed else { return }
        do {
            let json = try WireFraming.makeJSONEncoder().encode(message)
            let frame = try WireFraming.encodeFrame(type: .handshake, payload: json)
            if closeAfterSend { rejecting = true }
            connection.send(frame) { [weak self] in
                if closeAfterSend { self?.close() }
            }
        } catch {
            close()
        }
    }

    private func readNextFrame() {
        guard !isClosed, !rejecting else { return }
        connection.receive { [weak self] type, payload in
            guard let self, !self.isClosed else { return }
            self.handleFrame(type: type, payload: payload)
            self.readNextFrame()
        }
    }

    private func handleFrame(type: WireFrameType, payload: Data) {
        switch type {
        case .handshake:
            // Handshake messages are strictly forbidden once authenticated
            guard !isAuthenticated else {
                close()
                return
            }
            do {
                let msg = try WireFraming.makeJSONDecoder().decode(HandshakeMessage.self, from: payload)
                switch msg {
                case .clientHello(let hello):
                    guard clientID == nil else { close(); return }
                    if let relayPeer {
                        guard hello.clientId == relayPeer.id, hello.clientIdentityPublicKey == relayPeer.identityPublicKey,
                              hello.pairingProof == nil else { throw CaffeinateCryptoError.identityKeyMismatch }
                    }
                    let reply = try handshake.processClientHello(hello)
                    clientID = hello.clientId
                    sendHandshake(reply)
                case .clientAuth(let auth):
                    let ready = try handshake.processClientAuth(auth)
                    guard !isClosed, let establishedCipher = handshake.cipher,
                          let peer = handshake.authenticatedPeer else {
                        close()
                        return
                    }
                    self.cipher = establishedCipher
                    self.authenticatedPeer = peer
                    self.handshakeTimeout?.cancel()
                    self.handshakeTimeout = nil
                    sendHandshake(ready)
                    onAuthenticated(peer)
                    // Push initial snapshot right after E2EE session establishment
                    Task { [weak self] in
                        guard let self else { return }
                        let snapshot = await self.snapshotProvider()
                        self.queue.async { [weak self] in
                            self?.sendEncrypted(.statusUpdate(snapshot))
                        }
                    }
                default:
                    close()
                }
            } catch let cryptoError as CaffeinateCryptoError {
                sendHandshake(
                    .rejected(HandshakeRejection(code: "auth_failed", reason: cryptoError.localizedDescription)),
                    closeAfterSend: true
                )
            } catch {
                sendHandshake(
                    .rejected(HandshakeRejection(code: "handshake_error", reason: error.localizedDescription)),
                    closeAfterSend: true
                )
            }

        case .encryptedApp:
            guard let cipher, let peer = authenticatedPeer else {
                close()
                return
            }
            do {
                let plaintext = try cipher.open(payload)
                let wire = try WireFraming.makeJSONDecoder().decode(WireMessage.self, from: plaintext)
                handleWireMessage(wire, peer: peer)
            } catch {
                // Any AEAD failure or replay immediately terminates the session
                close()
            }
        }
    }

    private func handleWireMessage(_ message: WireMessage, peer: PairedPeer) {
        switch message {
        case .command(let requestId, let command):
            if case .ping(let nonce) = command {
                sendEncrypted(.pong(nonce: nonce, serverTime: Date()))
                return
            }
            let operation = UUID()
            commands[operation] = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let result = await self.commandHandler(command, peer)
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else { return }
                    self.commands[operation] = nil
                    if command == .getStatus {
                        self.hostedRelayAdvertised = result.ok && self.relayPeer == nil && self.connection is TCPLink
                            && (try? self.trustStore.prepareIdentity().deviceId) == result.snapshot.deviceId
                            && self.trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey
                    }
                    self.sendEncrypted(
                        .commandResult(
                            requestId: requestId,
                            ok: result.ok,
                            message: result.message,
                            snapshot: result.snapshot,
                            hostedRelayVersion: command == .getStatus && self.hostedRelayAdvertised ? 1 : nil
                        )
                    )
                }
            }
        case .hostedRelayRequest(let requestId):
            guard hostedRelayAdvertised, relayPeer == nil, connection is TCPLink,
                  trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
                close()
                return
            }
            let operation = UUID()
            commands[operation] = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let relay = self.trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey
                    ? await self.hostedRelay(peer) : nil
                self.queue.async { [weak self] in
                    guard let self, !self.isClosed else { return }
                    self.commands[operation] = nil
                    // A revoke, disconnect or replacement may have completed
                    // while the owner persisted this phone's enrollment.
                    guard self.trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
                        self.close()
                        return
                    }
                    let allowed = relay?.isAutomaticHosted == true && relay?.isHosted == true
                    self.sendEncrypted(.hostedRelayResult(requestId: requestId, configuration: allowed ? relay : nil))
                }
            }
        default:
            break
        }
    }
}
