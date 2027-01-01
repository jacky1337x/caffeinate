import CryptoKit
import Foundation

/// Wrap the *entire* LAN frame, including the device handshake. The outer
/// secret is independent of relay admission and of the peers' pinned identities.
/// Each direction authenticates its implicit frame number; loss ends the link.
final class RelayFrameCodec {
    static let maximumSize = WireFraming.headerLength + WireFraming.maxFrameBodyLength + 12 + 16
    private let outgoing: SymmetricKey
    private let incoming: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(configuration: RelayConfiguration, host: Bool, channel: String) throws {
        guard let salt = RelayConfiguration.bytes(channel, length: 16) else { throw RelayError.protocolViolation }
        let secret = SymmetricKey(data: configuration.secretBytes)
        func key(fromHost: Bool) -> SymmetricKey {
            let direction = fromHost ? "host-to-join" : "join-to-host"
            return HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt,
                                          info: Data("caffeinate/relay/v1/\(direction)".utf8),
                                          outputByteCount: 32)
        }
        outgoing = key(fromHost: host)
        incoming = key(fromHost: !host)
    }

    private static func counter(_ number: UInt64) -> Data {
        withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }

    private static func check(_ frame: Data) throws {
        let header = WireFraming.headerLength
        guard let length = try? WireFraming.decodeHeader(frame.prefix(header)),
              frame.count == header + length,
              let byte = frame.dropFirst(header).first, WireFrameType(rawValue: byte) != nil else {
            throw RelayError.invalidFrame
        }
    }

    func seal(_ frame: Data) throws -> Data {
        try Self.check(frame)
        guard sent < UInt64.max,
              let combined = try? AES.GCM.seal(frame, using: outgoing, authenticating: Self.counter(sent)).combined else {
            throw RelayError.invalidFrame
        }
        sent += 1
        return combined
    }

    func open(_ bytes: Data) throws -> (WireFrameType, Data) {
        guard received < UInt64.max, bytes.count <= Self.maximumSize,
              let sealed = try? AES.GCM.SealedBox(combined: bytes),
              let frame = try? AES.GCM.open(sealed, using: incoming, authenticating: Self.counter(received)) else {
            throw RelayError.invalidFrame
        }
        try Self.check(frame)
        received += 1
        return try WireFraming.decodeBody(frame.dropFirst(WireFraming.headerLength))
    }
}

/// Only the configured server may receive the Bearer header. Let the system
/// perform the usual TLS trust evaluation; never retry with stored credentials.
final class RelayDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
    let ended: @Sendable (RelayError) -> Void

    init(ended: @escaping @Sendable (RelayError) -> Void) { self.ended = ended }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        ended(.rejected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            ended(.rejected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        ended(Self.failure(task, error))
    }

    static func failure(_ task: URLSessionTask, _ error: (any Error)?) -> RelayError {
        if let code = (task.response as? HTTPURLResponse)?.statusCode, code == 401 || code == 403 || (300...399).contains(code) {
            return .rejected
        }
        guard let code = (error as? URLError)?.code else { return .unavailable }
        if isRejection(code) { return .rejected }
        return code == .dataLengthExceedsMaximum ? .invalidFrame : .unavailable
    }

    static func isRejection(_ code: URLError.Code) -> Bool {
        switch code {
        case .secureConnectionFailed, .serverCertificateNotYetValid, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateUntrusted, .clientCertificateRejected,
             .clientCertificateRequired, .userAuthenticationRequired, .userCancelledAuthentication: return true
        default: return false
        }
    }
}

/// One WebSocket represents one host/phone link. FrameLink's serial queue
/// owns all state, including the authenticated counters and send backlog.
final class RelayLink: FrameLink, @unchecked Sendable {
    private struct Hello: Encodable {
        let version = 1
        let role: String
        let route: String
    }

    private struct Control: Decodable {
        let version: Int
        let type: String
        let channel: String?
        let code: String?
    }

    private struct Pending {
        let bytes: Data
        let completion: @Sendable () -> Void
    }

    private let configuration: RelayConfiguration
    private let host: Bool
    private let registered: @Sendable () -> Void
    private var isRegistered = false
    private var admission: Task<Void, Never>?
    private var issuedBearer: String?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var queue: DispatchQueue?
    private var closed: (@Sendable (any Error) -> Void)?
    private var registrationTimeout: DispatchWorkItem?
    private var codec: RelayFrameCodec?
    private var receiving = false
    private var pending: [Pending] = []

    init(configuration: RelayConfiguration, host: Bool, registered: @escaping @Sendable () -> Void = {}) {
        self.configuration = configuration
        self.host = host
        self.registered = registered
    }

    deinit { session?.invalidateAndCancel() }

    func start(on queue: DispatchQueue, ready: @escaping @Sendable () -> Void,
               closed: @escaping @Sendable (any Error) -> Void) {
        guard self.queue == nil else { return }
        self.queue = queue
        self.closed = closed
        guard configuration.isAutomaticHosted else {
            connect(on: queue, bearer: configuration.token, ready: ready)
            return
        }
        admission = Task { [weak self, configuration] in
            do {
                let bearer = try await HostedRelayAdmission.shared.bearer(for: configuration)
                queue.async { [weak self] in
                    guard let self, self.closed != nil else { return }
                    self.issuedBearer = bearer
                    self.connect(on: queue, bearer: bearer, ready: ready)
                }
            } catch {
                let failure = error as? RelayError ?? .unavailable
                queue.async { [weak self] in self?.fail(failure) }
            }
        }
    }

    private func connect(on queue: DispatchQueue, bearer: String, ready: @escaping @Sendable () -> Void) {
        let delegate = RelayDelegate { [weak self] failure in
            queue.async { [weak self] in
                // A final control response can precede EOF. Let the outstanding
                // read deliver its specific result instead of racing it.
                if self?.receiving == true, failure == .unavailable { return }
                self?.fail(failure)
            }
        }
        let options = URLSessionConfiguration.ephemeral
        options.httpShouldSetCookies = false
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.urlCache = nil
        let session = URLSession(configuration: options, delegate: delegate, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: configuration.endpoint)
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = RelayFrameCodec.maximumSize
        self.socket = task
        let hello = Hello(role: host ? "host" : "join", route: configuration.route)
        guard let data = try? JSONEncoder().encode(hello) else { fail(.protocolViolation); return }
        let timeout = DispatchWorkItem { [weak self] in self?.fail(.unavailable) }
        registrationTimeout = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        task.resume()
        task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self, weak task] error in
            guard let error, let task else { return }
            let failure = RelayDelegate.failure(task, error)
            queue.async { [weak self] in self?.fail(failure) }
        }
        readControl(ready: ready)
    }

    private func readControl(ready: @escaping @Sendable () -> Void) {
        read { [weak self] message in
            guard let self else { return }
            guard case .string(let text) = message, text.utf8.count <= 1024,
                  let reply = try? JSONDecoder().decode(Control.self, from: Data(text.utf8)), reply.version == 1 else {
                self.fail(.protocolViolation)
                return
            }
            self.registrationTimeout?.cancel()
            self.registrationTimeout = nil
            switch reply.type {
            case "registered" where self.host && !self.isRegistered && reply.channel == nil && reply.code == nil:
                self.isRegistered = true
                self.readControl(ready: ready)
                self.registered()
            case "ready" where self.host == self.isRegistered && reply.code == nil:
                guard let channel = reply.channel,
                      let codec = try? RelayFrameCodec(configuration: self.configuration, host: self.host, channel: channel) else {
                    self.fail(.protocolViolation)
                    return
                }
                self.codec = codec
                ready()
            case "error":
                switch reply.code {
                case "offline": self.fail(.offline)
                case "busy", "capacity": self.fail(.busy)
                case "invalid": self.fail(.rejected)
                default: self.fail(.protocolViolation)
                }
            default: self.fail(.protocolViolation)
            }
        }
    }

    private func read(_ completion: @escaping @Sendable (URLSessionWebSocketTask.Message) -> Void) {
        guard let queue, let socket else { return }
        guard !receiving else { fail(.protocolViolation); return }
        receiving = true
        socket.receive { [weak self] result in
            queue.async { [weak self] in
                guard let self, let socket = self.socket else { return }
                self.receiving = false
                switch result {
                case .success(let message): completion(message)
                case .failure(let error): self.fail(RelayDelegate.failure(socket, error))
                }
            }
        }
    }

    func receive(_ completion: @escaping @Sendable (WireFrameType, Data) -> Void) {
        guard codec != nil else { fail(.protocolViolation); return }
        read { [weak self] message in
            guard let self else { return }
            guard case .data(let bytes) = message, let codec = self.codec, let (type, payload) = try? codec.open(bytes) else {
                self.fail(.invalidFrame)
                return
            }
            completion(type, payload)
        }
    }

    func send(_ frame: Data, completion: @escaping @Sendable () -> Void) {
        guard let codec else { fail(.protocolViolation); return }
        // At most eight bounded frames, including the in-flight message.
        guard pending.count < 8 else { fail(.unavailable); return }
        guard let bytes = try? codec.seal(frame) else { fail(.invalidFrame); return }
        pending.append(Pending(bytes: bytes, completion: completion))
        if pending.count == 1 { writeNext() }
    }

    private func writeNext() {
        guard let queue, let socket, let first = pending.first else { return }
        socket.send(.data(first.bytes)) { [weak self] error in
            queue.async { [weak self] in
                guard let self, let socket = self.socket else { return }
                if let error { self.fail(RelayDelegate.failure(socket, error)); return }
                let item = self.pending.removeFirst()
                if !self.pending.isEmpty { self.writeNext() }
                item.completion()
            }
        }
    }

    func cancel() {
        closed = nil
        admission?.cancel()
        admission = nil
        issuedBearer = nil
        registrationTimeout?.cancel()
        registrationTimeout = nil
        pending.removeAll()
        codec = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func fail(_ error: RelayError) {
        let handler = closed
        let expired = error == .rejected && (socket?.response as? HTTPURLResponse)?.statusCode == 401
        if expired, let issuedBearer {
            Task { [configuration] in
                await HostedRelayAdmission.shared.invalidate(configuration, bearer: issuedBearer)
            }
            cancel()
            handler?(RelayError.unavailable) // renew on normal backoff after a signing-key rotation
        } else {
            cancel()
            handler?(error)
        }
    }
}
