import AppKit

/// AppKit waits in a nested event loop for a .terminateLater reply. Enter
/// that loop from a run-loop source, outside a main-queue dispatch block.
/// Otherwise a SIGTERM handler can block its own MainActor cleanup task.
@MainActor
enum SessionTermination {
    static func request() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }
}

/// The user-session owner exists before any window and outlives every window.
/// The app and the LaunchAgent use the same lifecycle under one exclusive lease.
@MainActor
final class SessionRuntime: NSObject {
    let state: AppState
    let lease: SessionLease
    private let center: NotificationCenter
    private var started = false
    private var finished = false
    private var pendingQuit = false

    init(lease: SessionLease, state: AppState, center: NotificationCenter) {
        self.lease = lease
        self.state = state
        self.center = center
    }

    func start() {
        guard !started, !finished else { return }
        started = true
        state.bootstrap(previousExitInterrupted: lease.interrupted)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.willSleepNotification: state.workspaceSignal(.systemWillSleep)
        case NSWorkspace.didWakeNotification: state.workspaceSignal(.systemDidWake)
        case NSWorkspace.screensDidSleepNotification: state.workspaceSignal(.screensDidSleep)
        case NSWorkspace.screensDidWakeNotification: state.workspaceSignal(.screensDidWake)
        default: break
        }
    }

    /// AppKit expects a single reply for an outstanding deferred termination.
    func shouldTerminate(reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        guard !pendingQuit else { return .terminateLater }
        guard state.needsTerminationCleanup else { return .terminateNow }
        pendingQuit = true
        Task { @MainActor in
            let restored = await state.prepareForTermination()
            guard !finished else { return }
            if !restored { pendingQuit = false }
            reply(restored)
        }
        return .terminateLater
    }

    func finish() {
        guard !finished else { return }
        finished = true
        center.removeObserver(self)
        state.shutdown()
        if !state.needsTerminationCleanup { lease.markCleanExit() }
    }
}
