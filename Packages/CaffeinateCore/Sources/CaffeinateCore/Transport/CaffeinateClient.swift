import Foundation
import Network

/// Connection lifecycle state exposed to the iOS UI.
public enum ClientConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case handshaking
    case connected(peer: PairedPeer)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

public enum CaffeinateClientError: Error, LocalizedError, Sendable {
    case notConnected
    case commandTimedOut
    case serverRejected(String)
    case connectionClosed
    case invalidEndpoint

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return String(localized: "Not connected to a Mac.", bundle: .module)
        case .commandTimedOut:
            return String(localized: "The Mac did not respond in time.", bundle: .module)
        case .serverRejected:
            return String(localized: "Your Mac declined the connection. Check that the devices are paired.", bundle: .module)
        case .connectionClosed:
            return String(localized: "The encrypted connection to your Mac was lost.", bundle: .module)
        case .invalidEndpoint:
            return String(localized: "Invalid network address or port.", bundle: .module)
        }
    }
}

/// Bonjour browser for discovering macOS Caffeinate hosts (`_caffeinate._tcp`) on the LAN.
public final class CaffeinateBrowser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.caffeinate.lan.browser", qos: .userInitiated)
    private var browser: NWBrowser?
    private let onUpdate: @Sendable ([DiscoveredHost]) -> Void
    private let onError: (@Sendable (NWError) -> Void)?

    public init(onError: (@Sendable (NWError) -> Void)? = nil,
                onUpdate: @escaping @Sendable ([DiscoveredHost]) -> Void) {
        self.onError = onError
        self.onUpdate = onUpdate
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.browser?.cancel()
            let params = NWParameters()
            params.includePeerToPeer = true
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
                type: LANConstants.bonjourServiceType,
                domain: LANConstants.bonjourDomain
            )
            let nwBrowser = NWBrowser(for: descriptor, using: params)
            nwBrowser.stateUpdateHandler = { [weak self, weak nwBrowser] state in
                guard let self, let nwBrowser, self.browser === nwBrowser else { return }
                switch state {
                case .waiting(let error), .failed(let error): self.onError?(error)
                default: break
                }
            }
            nwBrowser.browseResultsChangedHandler = { [weak self, weak nwBrowser] results, _ in
                guard let self, let nwBrowser, self.browser === nwBrowser else { return }
                let hosts: [DiscoveredHost] = results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    var deviceId: UUID?
                    var fingerprint: String?
                    var displayName = name
                    if case .bonjour(let txt) = result.metadata {
                        if let rawId = txt[LANConstants.txtDeviceIdKey] {
                            deviceId = UUID(uuidString: rawId)
                        }
                        fingerprint = txt[LANConstants.txtFingerprintKey]
                        if let advertisedName = txt[LANConstants.txtNameKey], !advertisedName.isEmpty {
                            displayName = advertisedName
                        }
                    }
                    let stableId = deviceId?.uuidString ?? name
                    return DiscoveredHost(
                        id: stableId,
                        serviceName: displayName,
                        deviceId: deviceId,
                        fingerprint: fingerprint,
                        endpoint: result.endpoint
                    )
                }.sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }
                self.onUpdate(hosts)
            }
            self.browser = nwBrowser
            nwBrowser.start(queue: self.queue)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.browser?.cancel()
            self?.browser = nil
        }
    }
}

/// Event callbacks emitted by `CaffeinateClient`.
public struct CaffeinateClientCallbacks: Sendable {
    public var onStateChanged: @Sendable (ClientConnectionState) -> Void
    public var onSnapshotReceived: @Sendable (MacPowerSnapshot) -> Void
    public var onPairedSuccessfully: @Sendable (PairedPeer) -> Void

    public init(
        onStateChanged: @escaping @Sendable (ClientConnectionState) -> Void = { _ in },
        onSnapshotReceived: @escaping @Sendable (MacPowerSnapshot) -> Void = { _ in },
        onPairedSuccessfully: @escaping @Sendable (PairedPeer) -> Void = { _ in }
    ) {
        self.onStateChanged = onStateChanged
        self.onSnapshotReceived = onSnapshotReceived
        self.onPairedSuccessfully = onPairedSuccessfully
    }
}

/// LAN E2EE client used by the iOS app to authenticate, pair, observe live telemetry,
/// and issue encrypted remote commands (toggle awake / clamshell shield / one-click lock screen).
public final class CaffeinateClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.caffeinate.lan.client", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let clientName: String
    private let trustStore: TrustStore
    private let deferReconnectMetadata: Bool
    private let callbacks: CaffeinateClientCallbacks

    private enum ReconnectState { case active, awaitingStatus, ready }
    private var reconnectState: ReconnectState = .active
    // A candidate can close after the handshake or status continuation
    // resumes, before its caller runs again. Preserve the actual cause so
    // transport loss permits fallback and protocol failures still stop it.
    private var reconnectFailure: (any Error)?

    // Cancellation can deliver callbacks after a new connection is already live.
    // Pin each callback to the link on which it was registered.
    private var connection: (any FrameLink)?
    private var handshake: ClientHandshakeMachine?
    private var cipher: E2EERecordCipher?
    private var connectedPeer: PairedPeer?
    private var currentHostHint: String?
    private var currentPortHint: UInt16?
    private var isAuthenticated = false
    private var isPairing = false
    private var isClosed = true
    private var handshakeTimeout: DispatchWorkItem?

    private enum PendingRequest {
        case command(isStatus: Bool, CheckedContinuation<(ok: Bool, message: String?, snapshot: MacPowerSnapshot), any Error>)
        case hostedRelay(CheckedContinuation<RelayConfiguration?, any Error>)

        func fail(_ error: any Error) {
            switch self {
            case .command(_, let reply): reply.resume(throwing: error)
            case .hostedRelay(let reply): reply.resume(throwing: error)
            }
        }
    }

    private var hostedRelayAdvertised = false
    private var pendingRequests: [UUID: PendingRequest] = [:]
    private var handshakeContinuation: CheckedContinuation<PairedPeer, any Error>?

    public init(
        clientName: String,
        trustStore: TrustStore,
        deferReconnectMetadata: Bool = false,
        callbacks: CaffeinateClientCallbacks = CaffeinateClientCallbacks()
    ) {
        self.clientName = clientName
        self.trustStore = trustStore
        self.deferReconnectMetadata = deferReconnectMetadata
        self.callbacks = callbacks
        queue.setSpecific(key: queueKey, value: true)
    }

    public var identity: DeviceIdentity {
        trustStore.localIdentity()
    }

    /// Pairs with a Mac using a scanned QR `PairingPayload` over either a discovered Bonjour endpoint
    /// or direct `hostHint:portHint`.
    public func pair(
        using payload: PairingPayload,
        endpoint: NWEndpoint? = nil
    ) async throws -> PairedPeer {
        guard !payload.isExpired else {
            throw CaffeinateCryptoError.pairingExpired
        }
        let target: NWEndpoint
        if let endpoint {
            target = endpoint
        } else if let host = payload.hostHint,
                  let port = payload.portHint,
                  let nwPort = NWEndpoint.Port(rawValue: port) {
            target = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        } else {
            throw CaffeinateClientError.invalidEndpoint
        }

        return try await openConnection(
            link: TCPLink(to: target),
            expectedServerId: payload.serverId,
            expectedServerPublicKey: payload.serverIdentityPublicKey,
            pairingSecret: payload.pairingSecret,
            hostHint: payload.hostHint,
            portHint: payload.portHint
        )
    }

    /// Reconnects to an already-paired Mac using its pinned Ed25519 identity key.
    public func connect(
        to peer: PairedPeer,
        endpoint: NWEndpoint,
        rememberEndpoint: Bool = true
    ) async throws -> PairedPeer {
        try verifyPin(peer)
        var hostHint: String?
        var portHint: UInt16?
        if rememberEndpoint, case .hostPort(let h, let p) = endpoint {
            hostHint = "\(h)"
            portHint = p.rawValue
        }
        return try await openConnection(
            link: TCPLink(to: endpoint),
            expectedServerId: peer.id,
            expectedServerPublicKey: peer.identityPublicKey,
            pairingSecret: nil,
            hostHint: hostHint,
            portHint: portHint
        )
    }

    public func connect(to peer: PairedPeer, relay: RelayConfiguration) async throws -> PairedPeer {
        try verifyPin(peer)
        return try await openConnection(link: RelayLink(configuration: relay, host: false),
                                        expectedServerId: peer.id, expectedServerPublicKey: peer.identityPublicKey,
                                        pairingSecret: nil, hostHint: nil, portHint: nil)
    }

    private func verifyPin(_ peer: PairedPeer) throws {
        guard let stored = trustStore.peer(id: peer.id) else { throw CaffeinateCryptoError.unauthorizedPeer }
        guard stored.identityPublicKey == peer.identityPublicKey else { throw CaffeinateCryptoError.identityKeyMismatch }
    }

    /// Commit the selected candidate only after a successful getStatus on
    /// this connection. Pairing and ordinary reconnects commit automatically.
    public func acceptReconnect() throws {
        try Task.checkCancellation()
        if DispatchQueue.getSpecific(key: queueKey) == true { return try acceptOnQueue() }
        try queue.sync { try acceptOnQueue() }
    }

    private func acceptOnQueue() throws {
        guard !isClosed, isAuthenticated, connection != nil, var peer = connectedPeer else {
            throw reconnectFailure ?? CaffeinateClientError.connectionClosed
        }
        guard reconnectState != .awaitingStatus else { throw CaffeinateClientError.notConnected }
        do {
            guard reconnectState == .ready else { return try verifyPin(peer) }
            // The peer returned at handshake time may have inherited stale
            // hints. Supply only hints observed by this particular connection.
            peer.lastHost = currentHostHint
            peer.lastPort = currentPortHint
            connectedPeer = try trustStore.recordAuthenticatedPeer(peer, pairing: false)
            reconnectState = .active
        } catch {
            teardown(error: error, notifyState: .failed(error.localizedDescription))
            throw error
        }
    }

    /// Only transport unavailability permits trying another user-selected route.
    public static func canTryNextRoute(after error: any Error) -> Bool {
        if error is NWError { return true }
        if let failure = error as? CaffeinateClientError {
            switch failure {
            case .commandTimedOut, .connectionClosed: return true
            default: return false
            }
        }
        if let failure = error as? RelayError {
            switch failure {
            case .unavailable, .busy, .offline: return true
            default: return false
            }
        }
        return false
    }

    public func disconnect() {
        // The owner can release this client immediately when switching Macs.
        // Keep it alive until cancellation and pending continuations finish.
        queue.async {
            self.teardown(error: nil, notifyState: .disconnected)
        }
    }

    /// Sends an E2EE-encrypted `RemoteCommand` and awaits the Mac's authenticated response.
    public func sendCommand(
        _ command: RemoteCommand,
        timeoutSeconds: TimeInterval = 8
    ) async throws -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot) {
        let requestId = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.reconnectState == .active || command == .getStatus else {
                    continuation.resume(throwing: CaffeinateClientError.notConnected)
                    return
                }
                self.sendRequest(.command(requestId: requestId, command: command), id: requestId,
                                 reply: .command(isStatus: command == .getStatus, continuation), timeout: timeoutSeconds)
            }
        }
    }

    /// Request only after accepting this connection's getStatus reply. Old
    /// servers and relay connections never receive the new message type.
    public func requestHostedRelay() async throws -> RelayConfiguration? {
        try Task.checkCancellation()
        let result: RelayConfiguration? = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let peer = self.connectedPeer, self.isAuthenticated, !self.isClosed else {
                    continuation.resume(throwing: CaffeinateClientError.notConnected)
                    return
                }
                guard self.reconnectState == .active, self.hostedRelayAdvertised, self.connection is TCPLink else {
                    continuation.resume(returning: nil)
                    return
                }
                do { try self.verifyPin(peer) }
                catch {
                    self.teardown(error: error, notifyState: .failed(error.localizedDescription))
                    continuation.resume(throwing: error)
                    return
                }
                let id = UUID()
                self.sendRequest(.hostedRelayRequest(requestId: id), id: id,
                                 reply: .hostedRelay(continuation), timeout: 8)
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func sendRequest(_ message: WireMessage, id: UUID, reply: PendingRequest, timeout: TimeInterval) {
        guard !isClosed, isAuthenticated, let cipher, let connection else {
            reply.fail(reconnectFailure ?? CaffeinateClientError.notConnected)
            return
        }
        do {
            let json = try WireFraming.makeJSONEncoder().encode(message)
            let frame = try WireFraming.encodeFrame(type: .encryptedApp, payload: cipher.seal(json))
            pendingRequests[id] = reply
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.pendingRequests.removeValue(forKey: id)?.fail(CaffeinateClientError.commandTimedOut)
            }
            send(frame, on: connection)
        } catch {
            reply.fail(error)
        }
    }

    // MARK: - Internal Connection & Handshake

    // Per-open flag, read and written only on this client's queue. Cancellation
    // can enqueue before the start block even after the task's last check.
    private final class Opening: @unchecked Sendable {
        var cancelled = false
    }

    private func openConnection(
        link: any FrameLink,
        expectedServerId: UUID?,
        expectedServerPublicKey: Data,
        pairingSecret: Data?,
        hostHint: String?,
        portHint: UInt16?
    ) async throws -> PairedPeer {
        let opening = Opening()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                queue.async { [self, link] in
                    guard !opening.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.teardown(error: nil, notifyState: nil)
                    self.reconnectFailure = nil

                    let identity: DeviceIdentity
                    do { identity = try self.trustStore.prepareIdentity() }
                    catch { continuation.resume(throwing: error); return }
                    self.connection = link
                    self.isPairing = pairingSecret != nil
                    self.handshake = ClientHandshakeMachine(
                        localIdentity: identity,
                        clientName: self.clientName,
                        expectedServerId: expectedServerId,
                        expectedServerPublicKey: expectedServerPublicKey,
                        pairingSecret: pairingSecret
                    )
                    self.cipher = nil
                    self.connectedPeer = nil
                    self.currentHostHint = hostHint
                    self.currentPortHint = portHint
                    self.isAuthenticated = false
                    self.isClosed = false
                    self.handshakeContinuation = continuation
                    self.callbacks.onStateChanged(.connecting)

                    let timeoutItem = DispatchWorkItem { [weak self, weak link] in
                        guard let self, let link, self.connection === link, !self.isAuthenticated else { return }
                        self.teardown(
                            error: CaffeinateClientError.commandTimedOut,
                            notifyState: .failed(String(localized: "Connection or handshake timed out", bundle: .module))
                        )
                    }
                    self.handshakeTimeout = timeoutItem
                    self.queue.asyncAfter(deadline: .now() + 10, execute: timeoutItem)

                    link.start(on: self.queue, ready: { [weak self, weak link] in
                        guard let self, let link, self.connection === link else { return }
                        self.callbacks.onStateChanged(.handshaking)
                        self.startHandshake()
                        self.readNextFrame()
                    }, closed: { [weak self, weak link] error in
                        guard let self, let link, self.connection === link else { return }
                        let state: ClientConnectionState = self.isAuthenticated && Self.canTryNextRoute(after: error)
                            ? .disconnected : .failed(error.localizedDescription)
                        self.teardown(error: error, notifyState: state)
                    })
                }
            }
        } onCancel: {
            self.queue.async {
                opening.cancelled = true
                guard self.connection === link else { return }
                self.teardown(error: CancellationError(), notifyState: .disconnected)
            }
        }
    }

    private func startHandshake() {
        guard let handshake else { return }
        let hello = handshake.startClientHello()
        sendHandshake(hello)
    }

    private func sendHandshake(_ message: HandshakeMessage) {
        guard !isClosed, let conn = connection else { return }
        do {
            let json = try WireFraming.makeJSONEncoder().encode(message)
            let frame = try WireFraming.encodeFrame(type: .handshake, payload: json)
            self.send(frame, on: conn)
        } catch {
            teardown(error: error, notifyState: .failed(error.localizedDescription))
        }
    }

    private func send(_ frame: Data, on conn: any FrameLink) {
        conn.send(frame) {}
    }

    private func readNextFrame() {
        guard !isClosed, let conn = connection else { return }
        conn.receive { [weak self, weak conn] type, payload in
            guard let self, let conn, self.connection === conn else { return }
            self.handleFrame(type: type, payload: payload)
            if self.connection === conn { self.readNextFrame() }
        }
    }

    private func handleFrame(type: WireFrameType, payload: Data) {
        switch type {
        case .handshake:
            guard !isAuthenticated, let handshake else {
                teardown(error: CaffeinateCryptoError.invalidCiphertext, notifyState: .failed(String(localized: "Unexpected unencrypted frame", bundle: .module)))
                return
            }
            do {
                let msg = try WireFraming.makeJSONDecoder().decode(HandshakeMessage.self, from: payload)
                switch msg {
                case .serverHello(let serverHello):
                    let clientAuth = try handshake.processServerHello(serverHello)
                    sendHandshake(clientAuth)
                case .serverReady(let ready):
                    guard let establishedCipher = handshake.cipher,
                          var serverPeer = handshake.verifiedServerPeer else {
                        teardown(error: CaffeinateCryptoError.handshakeNotComplete, notifyState: .failed(String(localized: "Unexpected handshake state", bundle: .module)))
                        return
                    }
                    guard isPairing || !ready.pairedNow else { throw CaffeinateCryptoError.unauthorizedPeer }
                    serverPeer.lastHost = currentHostHint
                    serverPeer.lastPort = currentPortHint
                    serverPeer.lastSeenAt = Date()
                    serverPeer = try trustStore.recordAuthenticatedPeer(
                        serverPeer, pairing: isPairing, deferReconnectMetadata: deferReconnectMetadata
                    )

                    self.cipher = establishedCipher
                    self.connectedPeer = serverPeer
                    self.isAuthenticated = true
                    self.reconnectState = deferReconnectMetadata && !isPairing ? .awaitingStatus : .active
                    self.handshakeTimeout?.cancel()
                    self.handshakeTimeout = nil

                    if ready.pairedNow {
                        callbacks.onPairedSuccessfully(serverPeer)
                    }
                    callbacks.onStateChanged(.connected(peer: serverPeer))
                    if let cont = handshakeContinuation {
                        handshakeContinuation = nil
                        cont.resume(returning: serverPeer)
                    }
                case .rejected(let rejection):
                    let err = CaffeinateClientError.serverRejected(rejection.reason)
                    teardown(error: err, notifyState: .failed(err.localizedDescription))
                default:
                    teardown(error: CaffeinateCryptoError.handshakeNotComplete, notifyState: .failed(String(localized: "Unknown handshake response", bundle: .module)))
                }
            } catch {
                teardown(error: error, notifyState: .failed(error.localizedDescription))
            }

        case .encryptedApp:
            guard isAuthenticated, let cipher else {
                teardown(error: CaffeinateCryptoError.handshakeNotComplete, notifyState: .failed(String(localized: "Unauthenticated data", bundle: .module)))
                return
            }
            do {
                let plaintext = try cipher.open(payload)
                let wire = try WireFraming.makeJSONDecoder().decode(WireMessage.self, from: plaintext)
                handleWireMessage(wire)
            } catch {
                teardown(error: error, notifyState: .failed(error.localizedDescription))
            }
        }
    }

    private func handleWireMessage(_ message: WireMessage) {
        switch message {
        case .statusUpdate(let snapshot):
            callbacks.onSnapshotReceived(snapshot)
        case .commandResult(let requestId, let ok, let msg, let snapshot, let version):
            if case .command(true, _)? = pendingRequests[requestId] {
                let verified = ok && snapshot.deviceId == connectedPeer?.id
                if reconnectState != .active { reconnectState = verified ? .ready : .awaitingStatus }
                hostedRelayAdvertised = verified && version == 1 && connection is TCPLink
            }
            callbacks.onSnapshotReceived(snapshot)
            guard case .command(_, let reply)? = pendingRequests[requestId] else { return }
            pendingRequests[requestId] = nil
            reply.resume(returning: (ok, msg, snapshot))
        case .hostedRelayResult(let requestId, let configuration):
            guard case .hostedRelay(let reply)? = pendingRequests[requestId], let peer = connectedPeer,
                  connection is TCPLink else { return }
            do { try verifyPin(peer) }
            catch {
                teardown(error: error, notifyState: .failed(error.localizedDescription))
                return
            }
            pendingRequests[requestId] = nil
            if let configuration, !configuration.isHosted || !configuration.isAutomaticHosted {
                reply.resume(throwing: RelayError.invalidConfiguration)
                return
            }
            reply.resume(returning: configuration)
        case .pong:
            break
        case .error:
            callbacks.onStateChanged(.failed(String(localized: "The Mac declined the request.", bundle: .module)))
        case .command, .hostedRelayRequest:
            break
        }
    }

    private func teardown(error: (any Error)?, notifyState: ClientConnectionState?) {
        let wasClosed = isClosed
        let resumeError = error ?? CaffeinateClientError.connectionClosed
        if reconnectState != .active { reconnectFailure = resumeError }
        isClosed = true
        isAuthenticated = false
        reconnectState = .active
        hostedRelayAdvertised = false
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        cipher = nil
        handshake = nil
        connectedPeer = nil
        connection?.cancel()
        connection = nil

        if let cont = handshakeContinuation {
            handshakeContinuation = nil
            cont.resume(throwing: resumeError)
        }
        let pending = pendingRequests
        pendingRequests.removeAll()
        for request in pending.values { request.fail(resumeError) }

        if let notifyState, !wasClosed || error != nil {
            callbacks.onStateChanged(notifyState)
        }
    }
}
