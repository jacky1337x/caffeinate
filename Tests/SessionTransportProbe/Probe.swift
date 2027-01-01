import Foundation

// A private embedded service can vend an endpoint without installing a
// launchd job. Discovery and fixture lifetime use this interface. The actual
// requests use SessionListener and SessionConnection with production checks.
@objc private protocol Discovery {
    func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint) -> Void)
    func acknowledgeStop()
}

// A second private XPC process plays the first GUI. Keep its connection
// open right up to process exit to exercise a lost UI without a polite detach.
@objc private protocol DisposableUI {
    func visit(_ endpoint: NSXPCListenerEndpoint, nonce: Data, reply: @escaping @Sendable (Data) -> Void)
    func finish()
}

private final class Broker: NSObject, NSXPCListenerDelegate, Discovery, DisposableUI, Sendable {
    let address: NSXPCListenerEndpoint?
    let requirement: String
    private let stopSent = DispatchGroup()
    @MainActor private var client: SessionConnection?

    init(address: NSXPCListenerEndpoint?, requirement: String) {
        self.address = address
        self.requirement = requirement
        if address != nil { stopSent.enter() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: address == nil ? DisposableUI.self : Discovery.self)
        connection.exportedObject = self
        connection.activate()
        return true
    }

    func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint) -> Void) {
        if let address { reply(address) }
    }

    // The send barrier and receipt by the host can occur in either order.
    // Don't tear down the disposable process until both have happened.
    func didSendStop() { stopSent.leave() }
    func acknowledgeStop() {
        stopSent.notify(queue: .main) { exit(EXIT_SUCCESS) }
    }

    func visit(_ endpoint: NSXPCListenerEndpoint, nonce: Data, reply: @escaping @Sendable (Data) -> Void) {
        Task { @MainActor in
            do {
                let connection = SessionConnection(endpoint: endpoint, requirement: try Probe.serviceRequirement())
                client = connection
                reply(try await connection.send(nonce, timeout: .seconds(5)))
            } catch {
                reply(Data())
            }
        }
    }

    func finish() { exit(EXIT_SUCCESS) }
}

@main @MainActor
struct Probe {
    static let host = "com.caffeinate.test.transport"
    static let service = host + ".service"
    static let ui = host + ".ui"
    static let stop = Data("stop".utf8)
    static func stage(_ message: String) {
        FileHandle.standardError.write(Data("[XPC probe] \(message)\n".utf8))
    }

    static var app: URL {
        let bundle = Bundle.main.bundleURL
        if Bundle.main.bundleIdentifier == host { return bundle }
        return bundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    static func serviceRequirement() throws -> String {
        let path = app.appending(path: "Contents/XPCServices/TransportProbeService.xpc")
        return try SessionPeer.requirement(for: path, identifier: service)
    }
    static func uiRequirement() throws -> String {
        let path = app.appending(path: "Contents/XPCServices/TransportProbeUI.xpc")
        return try SessionPeer.requirement(for: path, identifier: ui)
    }

    struct Receipt: Codable {
        let pid: pid_t
        let count: Int
        let payload: Data
        let marker: String
    }

    static func main() throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            print("Timed out running the private XPC probe.")
            exit(EXIT_FAILURE)
        }
        if Bundle.main.bundleIdentifier != host {
            let requirement = try SessionPeer.requirement(for: app, identifier: host)
            let address = Bundle.main.bundleIdentifier == service ? NSXPCListener.anonymous() : nil
            let broker = Broker(address: address?.endpoint, requirement: requirement)
            let session = try address.map { listener in
                // Pin both signed clients. The service sees the disposable
                // child first, then the host after the child has exited.
                let clients = try "(\(requirement)) or (\(uiRequirement()))"
                return serve(on: listener, requirement: clients, broker: broker)
            }
            let listener = NSXPCListener.service()
            listener.delegate = broker
            withExtendedLifetime((session, broker)) { listener.resume() }
        } else {
            Task {
                do {
                    try await check()
                    exit(EXIT_SUCCESS)
                } catch {
                    print("Cross-process XPC probe failed: \(error)")
                    exit(EXIT_FAILURE)
                }
            }
            dispatchMain()
        }
    }

    private static func serve(on address: NSXPCListener, requirement: String, broker: Broker) -> SessionListener {
        var count = 0
        let session = SessionListener(listener: address, requirement: requirement, onReplySent: { data in
            if data == stop { broker.didSendStop() }
        }) { payload in
            if payload == stop { return stop }
            guard let nonce = UUID(uuidString: String(decoding: payload, as: UTF8.self)),
                  let defaults = UserDefaults(suiteName: host + "." + nonce.uuidString),
                  let marker = defaults.string(forKey: "marker") else { return Data() }
            defaults.set(getpid(), forKey: "owner")
            defaults.synchronize()
            count += 1
            return (try? JSONEncoder().encode(Receipt(pid: getpid(), count: count, payload: payload, marker: marker))) ?? Data()
        }
        session.start()
        return session
    }

    static func discoveryConnection() throws -> NSXPCConnection {
        let broker = NSXPCConnection(serviceName: service)
        broker.setCodeSigningRequirement(try serviceRequirement())
        broker.remoteObjectInterface = NSXPCInterface(with: Discovery.self)
        broker.activate()
        return broker
    }

    static func discover(_ broker: NSXPCConnection) async throws -> NSXPCListenerEndpoint {
        return try await withCheckedThrowingContinuation { continuation in
            let proxy = broker.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            guard let discovery = proxy as? Discovery else {
                continuation.resume(throwing: SessionTransportError.disconnected)
                return
            }
            discovery.endpoint { continuation.resume(returning: $0) }
        }
    }

    static func firstVisit(_ nonce: Data, address: NSXPCListenerEndpoint) async throws -> (pid_t, Receipt) {
        let child = NSXPCConnection(serviceName: ui)
        defer { child.invalidate() }
        child.setCodeSigningRequirement(try uiRequirement())
        child.remoteObjectInterface = NSXPCInterface(with: DisposableUI.self)
        child.activate()
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            let proxy = child.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            guard let client = proxy as? DisposableUI else {
                continuation.resume(throwing: SessionTransportError.disconnected)
                return
            }
            client.visit(address, nonce: nonce) { continuation.resume(returning: $0) }
        }
        let pid = child.processIdentifier
        guard pid > 0, pid != getpid(), let client = child.remoteObjectProxy as? DisposableUI else {
            throw SessionTransportError.identity
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: response)
        stage("Waiting for the first UI (PID \(pid)) to exit")
        client.finish()
        try await waitForExit(pid)
        return (pid, receipt)
    }

    static func waitForExit(_ pid: pid_t) async throws {
        // Signal zero only checks process existence. A lost XPC connection
        // by itself would not prove that the first GUI had actually exited.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while kill(pid, 0) == 0 {
            guard .now < deadline else { throw SessionTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard errno == ESRCH else { throw SessionTransportError.identity }
    }

    static func check() async throws {
        guard CommandLine.arguments.count == 2, let id = UUID(uuidString: CommandLine.arguments[1])?.uuidString else {
            throw SessionTransportError.identity
        }
        let nonce = Data(id.utf8)
        let marker = UUID().uuidString
        let suite = host + "." + id
        guard let defaults = UserDefaults(suiteName: suite) else { throw SessionTransportError.identity }
        defer {
            defaults.removePersistentDomain(forName: suite)
            defaults.synchronize()
        }
        defaults.set(marker, forKey: "marker")
        defaults.synchronize()

        // Keep discovery alive during handoff. The disposable UI still owns
        // the only session connection until its process actually exits.
        stage("Discovering the service for the first UI")
        let first = try discoveryConnection()
        defer { first.invalidate() }
        let address = try await discover(first)
        stage("Reading the first session reply")
        let (child, initial) = try await firstVisit(nonce, address: address)
        defaults.synchronize()
        stage("Checking the first service PID, count and shared defaults")
        guard initial.pid > 1, initial.pid == first.processIdentifier,
              initial.pid != getpid(), initial.pid != child, initial.count == 1, initial.payload == nonce,
              initial.marker == marker, defaults.integer(forKey: "owner") == initial.pid else {
            throw SessionTransportError.identity
        }

        // The host now plays the second GUI, discovering the service afresh.
        stage("Rediscovering service PID \(initial.pid) after UI exit")
        let second = try discoveryConnection()
        defer { second.invalidate() }
        let endpoint = try await discover(second)
        guard second.processIdentifier == initial.pid else { throw SessionTransportError.identity }
        first.invalidate()
        let next = try SessionConnection(endpoint: endpoint, requirement: serviceRequirement())
        defer { next.invalidate() }
        stage("Reading the reconnected session")
        let resumed = try await next.send(nonce, timeout: .seconds(5))
        let result = try JSONDecoder().decode(Receipt.self, from: resumed)
        stage("Checking service PID \(result.pid) and count \(result.count)")
        guard result.pid == initial.pid, result.count == 2, result.payload == nonce, result.marker == marker else {
            throw SessionTransportError.identity
        }
        stage("Waiting for the stop reply")
        guard try await next.send(stop, timeout: .seconds(5)) == stop,
              let control = second.remoteObjectProxy as? Discovery else {
            throw SessionTransportError.disconnected
        }
        stage("Acknowledging the reply and waiting for service exit")
        control.acknowledgeStop()
        try await waitForExit(initial.pid)
        print("Cross-process XPC passed (UI \(child) exited, UI \(getpid()) reconnected to service \(initial.pid)), including shared defaults and stop.")
    }
}
