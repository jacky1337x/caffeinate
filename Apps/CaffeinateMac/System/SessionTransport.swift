import Foundation
import Security
import os

enum SessionTransportError: Error, Equatable {
    case identity, disconnected, messageTooLarge, timedOut
}

/// Test fixtures supply their own signed bundle family at construction.
/// The shipped app and service never accept overrides from the environment.
struct SessionEndpoint {
    static let production = SessionEndpoint(appIdentifier: "com.caffeinate.mac")
    let appIdentifier: String
    var serviceIdentifier: String { appIdentifier + ".service" }
    var name: String { appIdentifier + ".session" }
}

enum SessionPeer {
    static let requestLimit = 8 * 1024
    static let replyLimit = 1024 * 1024

    /// Pin the exact other executable in this installation. In particular,
    /// ad-hoc builds have no team and must never trust a bundle ID alone.
    static func requirement(for app: URL, identifier: String) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess else {
            throw SessionTransportError.identity
        }
        let peer = try signature(code)
        let local = try ownSignature()
        guard peer[kSecCodeInfoIdentifier as String] as? String == identifier,
              peer[kSecCodeInfoTeamIdentifier as String] as? String ==
                local[kSecCodeInfoTeamIdentifier as String] as? String else {
            throw SessionTransportError.identity
        }
        return try requirement(peer)
    }

    static func currentRequirement() throws -> String { try requirement(ownSignature()) }

    private static func ownSignature() throws -> [String: Any] {
        var own: SecCode?
        var code: SecStaticCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &code) == errSecSuccess, let code else {
            throw SessionTransportError.identity
        }
        return try signature(code)
    }

    private static func signature(_ code: SecStaticCode) throws -> [String: Any] {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signature = info as? [String: Any] else { throw SessionTransportError.identity }
        return signature
    }

    private static func requirement(_ info: [String: Any]) throws -> String {
        guard let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            throw SessionTransportError.identity
        }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return "cdhash H\"\(hex)\""
    }
}

// A nil request is an identity probe. No application message is sent until
// XPC has authenticated the reply and the client can inspect the peer UID.
@objc private protocol SessionExchange {
    func exchange(_ data: Data?, reply: @escaping @Sendable (Data?) -> Void)
}

@MainActor
final class SessionListener {
    typealias Handler = @MainActor @Sendable (Data) async -> Data
    typealias ReplySent = @MainActor @Sendable (Data) -> Void

    private let listener: NSXPCListener
    private let receiver: SessionReceiver

    convenience init(service: SessionEndpoint = .production, onReplySent: ReplySent? = nil, handler: @escaping Handler) throws {
        // The service is nested at Contents/Helpers/CaffeinateService.app.
        let gui = Bundle.main.bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let requirement = try SessionPeer.requirement(for: gui, identifier: service.appIdentifier)
        self.init(listener: NSXPCListener(machServiceName: service.name),
                  requirement: requirement, onReplySent: onReplySent, handler: handler)
    }

    init(listener: NSXPCListener, requirement: String, onReplySent: ReplySent? = nil, handler: @escaping Handler) {
        self.listener = listener
        receiver = SessionReceiver(handler: handler, onReplySent: onReplySent)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = receiver
    }

    func start() { listener.activate() }

    func stop() {
        receiver.stop()
        listener.invalidate()
    }

    isolated deinit { stop() }
}

private final class SessionReceiver: NSObject, NSXPCListenerDelegate, SessionExchange, Sendable {
    // Foundation accepts and invalidates connections on its own queues.
    // Keep non-Sendable connections behind this lock. Nil closes admission.
    private let peers = OSAllocatedUnfairLock<[ObjectIdentifier: NSXPCConnection]?>(uncheckedState: [:])
    private let handler: SessionListener.Handler
    private let onReplySent: SessionListener.ReplySent?

    init(handler: @escaping SessionListener.Handler, onReplySent: SessionListener.ReplySent?) {
        self.handler = handler
        self.onReplySent = onReplySent
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        let id = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: SessionExchange.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self] in
            self?.peers.withLockUnchecked { $0?[id] = nil }
        }
        return peers.withLockUnchecked { active in
            guard active != nil else { return false }
            active?[id] = connection
            connection.activate()
            return true
        }
    }

    func exchange(_ data: Data?, reply: @escaping @Sendable (Data?) -> Void) {
        guard let connection = NSXPCConnection.current(), connection.effectiveUserIdentifier == geteuid() else {
            reply(nil)
            return
        }
        guard let data else { reply(Data()); return }
        guard data.count <= SessionPeer.requestLimit else { reply(nil); return }
        let id = ObjectIdentifier(connection)
        Task { @MainActor in
            guard peers.withLockUnchecked({ $0?[id] != nil }) else { reply(nil); return }
            let result = await handler(data)
            guard result.count <= SessionPeer.replyLimit else { reply(nil); return }
            reply(result)
            // A shutdown reply must leave the process before it terminates.
            // This barrier indicates a completed send, not receipt by the GUI.
            if let onReplySent {
                peers.withLockUnchecked { active in
                    active?[id]?.scheduleSendBarrierBlock { @Sendable in
                        Task { @MainActor in onReplySent(result) }
                    }
                }
            }
        }
    }

    func stop() {
        peers.withLockUnchecked { active in
            active?.values.forEach { $0.invalidate() }
            active = nil
        }
    }
}

/// A single connection lifetime. After an interruption, callers must create a
/// fresh connection explicitly and decide whether to refresh state.
@MainActor
final class SessionConnection {
    private let connection: NSXPCConnection
    private var closed = false
    private var authenticated = false
    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let timer: Task<Void, Never>
    }
    private var pending: [UUID: Pending] = [:]

    convenience init(service: SessionEndpoint = .production) throws {
        let agent = Bundle.main.bundleURL.appending(path: "Contents/Helpers/CaffeinateService.app")
        let requirement = try SessionPeer.requirement(for: agent, identifier: service.serviceIdentifier)
        self.init(connection: NSXPCConnection(machServiceName: service.name), requirement: requirement)
    }

    convenience init(endpoint: NSXPCListenerEndpoint, requirement: String) {
        self.init(connection: NSXPCConnection(listenerEndpoint: endpoint), requirement: requirement)
    }

    private init(connection: NSXPCConnection, requirement: String) {
        self.connection = connection
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: SessionExchange.self)
        Self.preventReconnect(connection)
        // Enqueue replies and invalidation on the main queue in the same
        // order Foundation delivered them, including the final quit reply.
        connection.invalidationHandler = { @Sendable [weak self] in
            DispatchQueue.main.async { self?.invalidate() }
        }
        connection.activate()
    }

    // Invalidate immediately on Foundation's queue. A later poll must not
    // silently reconnect a stale Mach connection and restart a stopped agent.
    nonisolated private static func preventReconnect(_ connection: NSXPCConnection) {
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
    }

    func send(_ data: Data, timeout: Duration) async throws -> Data {
        guard data.count <= SessionPeer.requestLimit else { throw SessionTransportError.messageTooLarge }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        if !authenticated {
            _ = try await exchange(nil, deadline: deadline)
            authenticated = true
        }
        return try await exchange(data, deadline: deadline)
    }

    private func exchange(_ data: Data?, deadline: ContinuousClock.Instant) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw SessionTransportError.disconnected }
        guard deadline > .now else {
            invalidate()
            throw SessionTransportError.timedOut
        }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let timer = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard pending[id] != nil else { return }
                close(.timedOut)
            }
            pending[id] = Pending(continuation: continuation, timer: timer)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] _ in
                DispatchQueue.main.async { self?.invalidate() }
            }
            guard let remote = proxy as? SessionExchange else { invalidate(); return }
            remote.exchange(data) { [weak self] response in
                DispatchQueue.main.async { self?.received(response, id: id) }
            }
        }
    }

    private func received(_ response: Data?, id: UUID) {
        guard !closed else { return }
        // Only the probe can establish the UID. A service exiting just after
        // sending its last reply may already have lost its live peer metadata.
        guard authenticated || connection.effectiveUserIdentifier == geteuid() else { close(.identity); return }
        guard let response, response.count <= SessionPeer.replyLimit else { close(.messageTooLarge); return }
        guard let call = pending.removeValue(forKey: id) else { return }
        call.timer.cancel()
        call.continuation.resume(returning: response)
    }

    func invalidate() { close(.disconnected) }

    private func close(_ error: SessionTransportError) {
        guard !closed else { return }
        closed = true
        connection.invalidate()
        for call in pending.values {
            call.timer.cancel()
            call.continuation.resume(throwing: error)
        }
        pending.removeAll()
    }

    isolated deinit { invalidate() }
}
