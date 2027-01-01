import AppKit

/// The user session owns the resources. The dashboard is created on demand.
@main
@MainActor
final class CaffeinateMacAppDelegate: NSObject, NSApplicationDelegate {
    private let runtime: SessionRuntime
    private var statusBarController: StatusBarController?
    private var mainWindowController: MainWindowController?
    private var terminationSignal: (any DispatchSourceSignal)?

    private init(lease: SessionLease, settings: StartupSettings) {
        runtime = SessionRuntime(lease: lease, state: AppState(configFile: .standard, startup: settings),
                                 center: NSWorkspace.shared.notificationCenter)
        super.init()
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let settings = StartupSettings(defaults: .standard)
        settings.service.refresh()
        if let selection = settings.service.activeSelection {
            ServiceInterface.run(settings: settings, selection: selection, startIfNeeded: true)
            return
        }
        do {
            // Acquire ownership before decoding timers, opening Keychain or
            // attempting recovery, even if this copy was started from a shell.
            let delegate = try CaffeinateMacAppDelegate(lease: SessionLease.acquire(), settings: settings)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        } catch SessionLease.Failure.inUse {
            if let identifier = Bundle.main.bundleIdentifier,
               let owner = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .first(where: { $0 != NSRunningApplication.current && !$0.isTerminated }) {
                owner.activate()
            } else if let selection = settings.service.selection {
                // The system may have changed approval while an earlier
                // session is still draining. Never start a second owner.
                ServiceInterface.run(settings: settings, selection: selection, startIfNeeded: false)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn’t start Caffeinate")
            alert.informativeText = String(localized: "Check access to the Caffeinate folder in Application Support. No power settings were changed.")
            alert.runModal()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Funnel a polite process termination through the same AppKit
        // cleanup and authorization flow as the menu's Quit command.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { SessionTermination.request() }
        terminationSignal = source
        source.activate()
        runtime.start()
        let settings = runtime.state.startup
        settings.changeService = { [weak self] enable in
            guard let self else { return }
            await self.runtime.state.startup.service.setEnabled(enable, whileHolding: self.runtime.lease)
        }
        settings.onIconChange = { [weak self] visible in self?.setIconVisible(visible) }
        setIconVisible(settings.showsIcon)

        let login = Self.launchedAtLogin
        let first = !UserDefaults.standard.bool(forKey: "caffeinate.hasLaunchedBefore")
        if settings.shouldShowDashboard(firstLaunch: first, login: login,
                                        requested: CommandLine.arguments.contains("--show-window")) {
            showDashboard()
        }
    }

    static var launchedAtLogin: Bool {
        NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    private func setIconVisible(_ visible: Bool) {
        if !visible {
            statusBarController?.invalidate()
            statusBarController = nil
        } else if statusBarController == nil {
            statusBarController = StatusBarController(
                appState: runtime.state,
                onOpenDashboard: { [weak self] in self?.showDashboard() },
                onQuit: { SessionTermination.request() }
            )
        }
    }

    private func showDashboard() {
        if mainWindowController == nil {
            mainWindowController = MainWindowController(appState: runtime.state) { [weak self] in
                self?.mainWindowController = nil
            }
        }
        UserDefaults.standard.set(true, forKey: "caffeinate.hasLaunchedBefore")
        mainWindowController?.showAndActivate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        runtime.shouldTerminate { [weak self] restored in
            sender.reply(toApplicationShouldTerminate: restored)
            if !restored { self?.showDashboard() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminationSignal?.cancel()
        runtime.state.startup.onIconChange = nil
        setIconVisible(false)
        runtime.finish()
    }
}
