import AppKit
import CaffeinateCore

/// UI process in service mode. This path never creates AppState, touches the
/// Keychain, runs migration, or requests assertions, even on connection failure.
@MainActor
final class ServiceInterface: NSObject, NSApplicationDelegate {
    private let settings: StartupSettings
    private let client: ServiceClient
    private var dashboard: MainWindowController?
    private var item: NSStatusItem?
    private var polling: Task<Void, Never>?
    private var signalSource: (any DispatchSourceSignal)?
    private var detaching = false
    private var terminating = false

    static func run(settings: StartupSettings, selection: UUID, startIfNeeded: Bool) {
        let delegate = ServiceInterface(settings: settings, selection: selection, startIfNeeded: startIfNeeded)
        NSApp.delegate = delegate
        withExtendedLifetime(delegate) { NSApp.run() }
    }

    private let startIfNeeded: Bool

    private init(settings: StartupSettings, selection: UUID, startIfNeeded: Bool) {
        self.startIfNeeded = startIfNeeded
        self.settings = settings
        self.client = ServiceClient(selection: selection)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { SessionTermination.request() }
        signalSource = source
        source.activate()
        settings.onIconChange = { [weak self] _ in self?.updateIcon() }
        client.onDisconnect = { [weak self] in self?.showDashboard() }
        updateIcon()
        if !CaffeinateMacAppDelegate.launchedAtLogin || CommandLine.arguments.contains("--show-window") {
            showDashboard()
        }
        polling = Task { @MainActor [weak self, client, startIfNeeded] in
            await client.connect(startIfNeeded: startIfNeeded)
            while !Task.isCancelled {
                self?.updateIcon()
                do { try await Task.sleep(for: self?.dashboard == nil ? .seconds(5) : .seconds(1)) }
                catch { return }
                await client.refresh()
            }
        }
    }

    private func updateIcon() {
        guard settings.showsIcon else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            item = NSStatusBar.system.statusItem(withLength: MenuBarIcon.width)
            item?.button?.target = self
            item?.button?.action = #selector(showDashboard)
        }
        guard let button = item?.button else { return }
        let mode = client.connected ? client.snapshot?.status.mode : nil
        MenuBarIcon.configure(button, mode: mode)
        button.toolTip = mode?.displayName ?? String(localized: "Not connected")
    }

    @objc private func showDashboard() {
        if dashboard == nil {
            let view = ServiceDashboardView(
                client: client, startup: settings, detach: { [weak self] in self?.detach() },
                quit: { SessionTermination.request() }, disable: { [weak self] in self?.disable() }
            )
            dashboard = MainWindowController(content: view, size: NSSize(width: 620, height: 640),
                                             minimum: NSSize(width: 510, height: 440)) { [weak self] in
                self?.dashboard = nil
            }
            Task { await client.refresh() }
        }
        dashboard?.showAndActivate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func detach() {
        guard !terminating, !settings.service.changing, !client.busy else { return }
        detaching = true
        SessionTermination.request()
    }

    private func disable() {
        guard !terminating, !settings.service.changing, !client.busy else { return }
        Task {
            if await client.endSession(settings.service, unregister: true) { detach() }
            else { showDashboard() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if detaching { return .terminateNow }
        if terminating { return .terminateLater }
        guard !client.busy, !settings.service.changing else {
            showDashboard()
            return .terminateCancel
        }
        terminating = true
        Task {
            let stopped = await client.endSession(settings.service, unregister: false)
            terminating = false
            sender.reply(toApplicationShouldTerminate: stopped)
            if !stopped { showDashboard() }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        polling?.cancel()
        signalSource?.cancel()
        settings.onIconChange = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        client.detach()
    }
}
