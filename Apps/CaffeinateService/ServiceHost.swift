import AppKit

/// A launchd job in the signed-in user's Aqua session. No windows, menu item
/// or unconditional startup of the power controller on Mach service lookup.
@MainActor
final class ServiceHost: NSObject, NSApplicationDelegate {
    private let session: ServiceSession
    private let endpoint: SessionEndpoint
    private var listener: SessionListener?
    private var signalSource: (any DispatchSourceSignal)?
    private var pendingTermination = false

    private init(endpoint: SessionEndpoint, session: ServiceSession) {
        self.endpoint = endpoint
        self.session = session
    }

    static func run(endpoint: SessionEndpoint, create: @escaping (UUID) throws -> SessionRuntime) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = ServiceHost(endpoint: endpoint, session: ServiceSession(create: create))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { SessionTermination.request() }
        signalSource = source
        source.activate()
        do {
            listener = try SessionListener(service: endpoint, onReplySent: { [weak self] data in
                guard self?.session.finished == true,
                      case .stopped = try? JSONDecoder().decode(ServiceReply.self, from: data) else { return }
                SessionTermination.request()
            }) { [session] data in
                let result = await session.handle(data)
                if session.finished {
                    // The UI might disappear before XPC can send the reply.
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        SessionTermination.request()
                    }
                }
                return result
            }
            listener?.start()
        } catch {
            SessionTermination.request()
            return
        }
        Task { @MainActor [session] in
            try? await Task.sleep(for: .seconds(15))
            if session.idle { SessionTermination.request() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if session.finished { return .terminateNow }
        if pendingTermination { return .terminateLater }
        // A quit over XPC is already draining. Its completion will request
        // termination again, or leave the service alive on a failed restore.
        if session.ending { return .terminateCancel }
        pendingTermination = true
        Task { @MainActor in
            let stopped = await session.stop()
            pendingTermination = false
            sender.reply(toApplicationShouldTerminate: stopped)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        signalSource?.cancel()
        listener?.stop()
        session.finish()
    }
}
