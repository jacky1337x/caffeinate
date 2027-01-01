import Foundation
import Network

/// All operations and completions are serialized on the queue passed to start.
/// One receive consumes one complete, size-checked WireFraming frame. The
/// endpoint handshake and record layer do not depend on the underlying route.
protocol FrameLink: AnyObject, Sendable {
    func start(on queue: DispatchQueue, ready: @escaping @Sendable () -> Void,
               closed: @escaping @Sendable (any Error) -> Void)
    func receive(_ completion: @escaping @Sendable (WireFrameType, Data) -> Void)
    func send(_ frame: Data, completion: @escaping @Sendable () -> Void)
    func cancel()
}

final class TCPLink: FrameLink, @unchecked Sendable {
    private let connection: NWConnection
    private var closed: (@Sendable (any Error) -> Void)?
    private var started = false

    init(_ connection: NWConnection) { self.connection = connection }

    convenience init(to endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        self.init(NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp)))
    }

    func start(on queue: DispatchQueue, ready: @escaping @Sendable () -> Void,
               closed: @escaping @Sendable (any Error) -> Void) {
        self.closed = closed
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.closed != nil else { return }
            switch state {
            case .ready where !self.started:
                self.started = true
                ready()
            case .failed(let error), .waiting(let error): self.fail(error)
            case .cancelled: self.fail(CaffeinateClientError.connectionClosed)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func read(_ count: Int, _ completion: @escaping @Sendable (Data) throws -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let self, self.closed != nil else { return }
            if let error { self.fail(error); return }
            guard let data, data.count == count else { self.fail(CaffeinateClientError.connectionClosed); return }
            do { try completion(data) } catch { self.fail(error) }
        }
    }

    func receive(_ completion: @escaping @Sendable (WireFrameType, Data) -> Void) {
        read(WireFraming.headerLength) { [weak self] header in
            self?.read(try WireFraming.decodeHeader(header)) { body in
                let (type, payload) = try WireFraming.decodeBody(body)
                completion(type, payload)
            }
        }
    }

    func send(_ frame: Data, completion: @escaping @Sendable () -> Void) {
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, self.closed != nil else { return }
            if let error { self.fail(error) } else { completion() }
        })
    }

    func cancel() {
        closed = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func fail(_ error: any Error) {
        let handler = closed
        cancel()
        handler?(error)
    }
}
