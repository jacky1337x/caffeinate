import AppKit
import CaffeinateCore
import SwiftUI

/// Offscreen AppKit windows with synthetic telemetry and in-memory trust.
/// No production control, registration, Keychain or hardware actions.
@MainActor private final class FixtureChannel: ServiceChannel {
    var reply = Data()
    func send(_ data: Data, timeout: Duration) async throws -> Data { reply }
    func invalidate() {}
}

@main @MainActor
struct MacInterfaceProbe {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do { try await render(); exit(0) }
            catch { print(error); exit(1) }
        }
        app.run()
    }

    static func render() async throws {
        let domain = Bundle.main.bundleIdentifier!
        let defaults = UserDefaults.standard
        defer { defaults.removePersistentDomain(forName: domain) }
        let service = ServiceRegistration(defaults: defaults, read: { .off }, change: { _ in })
        let startup = StartupSettings(defaults: defaults, service: service,
                                      read: { StartupSettings.loginStatus(.notFound) },
                                      change: { _ in }, openSettings: {})
        startup.changeService = { _ in }
        startup.refresh()
        precondition(startup.canChangeLogin && !startup.loginRequested)
        service.refresh()
        let language = Bundle.main.preferredLocalizations.first!
        if language == "en" {
            try statusIcons(dark: false)
            try statusIcons(dark: true)
        }
        let file = ConfigFile(url: URL(fileURLWithPath: "profile-\(language)/config.jsonc"))
        _ = try file.createIfNeeded(PowerPreferences.initial(lan: false))
        var sample = SystemTelemetry(isScreenLocked: false, idleSeconds: 12, isClamshellClosed: true,
                systemSleepDisabled: false, isOnACPower: true, batteryPercent: 100,
                displays: [
                    DisplayInfo(id: 11, name: "Studio 4K", width: 3840, height: 2160,
                                isBuiltin: false, isMain: true, isVirtual: false),
                    DisplayInfo(id: 12, name: "Desk 4K", width: 3840, height: 2160,
                                isBuiltin: false, isMain: false, isVirtual: false)
                ], displayFrames: [11: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                                   12: CGRect(x: 2560, y: 180, width: 2240, height: 1260)])
        let monitor = SystemMonitor { sample }
        let storage = InMemorySecureStorage()
        let trust = TrustStore(storage: storage)
        _ = try trust.prepareIdentity()
        let phones = ["Test iPhone", "Test iPad"].map { name in
            PairedPeer(id: UUID(), name: name, identityPublicKey: DeviceIdentity().publicKeyData)
        }
        for phone in phones { trust.upsertPeer(phone) }
        var ticks: UInt32 = 0
        var busy: UInt32 = 0
        let performance = PerformanceMonitor {
            ticks += 100
            busy += [12, 16, 23, 11, 10, 17, 14][Int(ticks / 100) % 7]
            let bytes = UInt64(busy)
            return .init(cpu: .init(user: busy, system: 0, idle: ticks - busy, nice: 0),
                         usedMemoryBytes: 114_640_000_000, totalMemoryBytes: 137_438_953_472,
                         interfaces: [1: .init(received: bytes * 6_000, sent: bytes * 1_000)])
        }
        let state = AppState(defaults: defaults, hostName: "MacBook Pro", configFile: file,
            storage: storage, loopbackOnly: true, monitor: monitor,
            assertions: PowerAssertionManager(acquire: { _, _ in 1 }, release: { _ in }),
            keeper: VirtualDisplayKeeper(create: { _ in nil }, online: { _ in false }),
            workDisplays: WorkDisplayManager(driver: .init(create: { _, _ in nil }, online: { _, _ in false },
                                                          configure: { _, _ in false }, observe: { _ in nil })),
            performance: performance,
            notifications: MonitorNotifications(defaults: defaults, readPermission: { .notRequested }),
            startup: startup,
            sleep: SystemSleepController(defaults: defaults, read: { false }, writeSynchronously: { _ in }, write: { _ in }),
            requestLock: { false })
        state.bootstrap()
        state.pairedPeers = []
        state.lanIPAddress = "192.0.2.10"
        defer { state.shutdown() }
        precondition(state.setAwakeMode(.clamshellShield, duration: .minutes(120)))
        let channel = FixtureChannel()
        channel.reply = try JSONEncoder().encode(ServiceReply.current(UUID(), ServiceSnapshot(
            status: state.localStatus(), workDisplays: [], displayRevision: UUID(), paired: 2, connected: 1,
            listeningPort: 53412, keepDisplayAwake: false, warning: nil, canRestoreSystemSleep: false
        ), problem: nil))
        let client = ServiceClient(selection: UUID()) { channel }
        await client.connect(startIfNeeded: true)
        let serviceView = ServiceDashboardView(client: client, startup: startup, detach: {}, quit: {}, disable: {})
        guard let visible = NSScreen.main?.visibleFrame else { throw CocoaError(.fileReadUnknown) }
        for dark in [false, true] {
            let suffix = (dark ? "-dark-" : "-") + language
            NSApp.appearance = .init(named: dark ? .darkAqua : .aqua)
            let dashboard = MainWindowController(appState: state, onClose: {})
            try await captureWindow(dashboard, "Overview" + suffix,
                                    expected: MainWindowController.dashboardSize(in: visible.size), dashboard: true)
            try await capture(serviceView, "Service" + suffix, 620, 640)
            try await popover(state, "Panel" + suffix)
        }
        if language == "en" { verifyDashboardFrames(state, visible: visible) }
        for section in DashboardSection.allCases {
            try await capture(DashboardWindowView(appState: state, section: section), section.rawValue + "-compact-" + language, 800, 600)
        }
        try await relayPreviews(state, phones: phones, language: language)
        state.cancelTimer()
        precondition(state.expiresAt == nil)
        try await popover(state, "Panel-shield-" + language)
        try await popover(state, "Panel-shield-dark-" + language)
        try await verifyPanelHeight(state, language: language)
        precondition(state.setAwakeMode(.standard))
        try await popover(state, "Panel-standard-" + language)
        try await capture(DashboardWindowView(appState: state), "Untimed-" + language, 900, 650)
        precondition(state.setAwakeMode(.off))
        sample = SystemTelemetry(displayListKnown: false, powerSourceKnown: false, lockStateKnown: false, lidStateKnown: false)
        monitor.refreshNow(force: true)
        try await capture(DashboardWindowView(appState: state), "Unknown-" + language, 800, 550)
        try await popover(state, "Panel-off-" + language)
        channel.reply = Data()
        await client.refresh()
        try await capture(serviceView, "Disconnected-" + language, 510, 540)
        try await capture(serviceView, "Disconnected-dark-" + language, 510, 540)
    }

    static func relayPreviews(_ state: AppState, phones: [PairedPeer], language: String) async throws {
        precondition(!state.relayEnabled && state.pairedPeers.isEmpty)
        try await capture(DashboardWindowView(appState: state, section: .relay), "Relay-" + language, 1200, 820)
        let phone = phones[0]
        state.pairedPeers = phones
        defer {
            phones.forEach { state.forgetRelay($0.id) }
            state.pairedPeers = []
        }
        try await capture(RelayEditor(appState: state, peer: phone), "SelfHosted-" + language, 510, 410)
        // In-memory fixtures only. Leave the global switch off throughout.
        for peer in phones {
            for endpoint in [RelayConfiguration.hostedEndpoint, "wss://relay.example.com/v1/relay"] {
                let route = try RelayConfiguration(endpoint: endpoint, token: UUID().uuidString,
                                                   secret: RelayConfiguration.generateSecret())
                try state.addRelay(route, for: peer)
            }
        }
        guard let row = state.relayRoutes[phone.id]?.first else { throw RelayError.invalidConfiguration }
        try state.setRelayRouteEnabled(false, routeID: row.id, for: phone)
        try await capture(DashboardWindowView(appState: state, section: .relay), "Relay-dark-" + language, 1200, 1120)
        precondition(!state.relayEnabled && state.relayRoutes.count == 2)
    }

    static func capture<V: View>(_ view: V, _ name: String, _ width: CGFloat, _ height: CGFloat) async throws {
        NSApp.appearance = .init(named: name.contains("-dark-") ? .darkAqua : .aqua)
        let size = NSSize(width: width, height: height)
        let controller = MainWindowController(
            content: view.environment(\.colorScheme, name.contains("-dark-") ? .dark : .light),
            size: size, minimum: NSSize(width: 480, height: 380), rememberFrame: false, onClose: {}
        )
        try await captureWindow(controller, name, expected: size, dashboard: view is DashboardWindowView)
    }

    static func captureWindow(_ controller: MainWindowController, _ name: String, expected: NSSize, dashboard: Bool) async throws {
        guard let window = controller.window, let frame = window.contentView?.superview else { throw CocoaError(.fileReadUnknown) }
        window.appearance = .init(named: name.contains("-dark-") ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.orderBack(nil)
        frame.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(190))
        // A manual resize here would mask a first-launch sizing regression.
        precondition(frame.bounds.size == expected, "Unexpected \(name) size: \(frame.bounds.size), expected \(expected)")
        if dashboard {
            precondition((window.toolbar?.items.count ?? 0) > 0, "Missing toolbar for \(name)")
        }
        try save(frame, name)
        window.close()
        window.setFrameAutosaveName("")
    }

    /// All frame names are scoped to the preview app's temporary preferences.
    static func verifyDashboardFrames(_ state: AppState, visible: NSRect) {
        let size = MainWindowController.dashboardSize(in:)
        precondition(size(NSSize(width: 3008, height: 1662)) == NSSize(width: 1360, height: 920))
        precondition(size(NSSize(width: 1440, height: 2530)) == NSSize(width: 1224, height: 920))
        precondition(size(NSSize(width: 1280, height: 760)) == NSSize(width: 1088, height: 684))
        let small = NSSize(width: 720, height: 500)
        precondition(size(small) == small)

        let name = MainWindowController.dashboardFrameName
        let expected = size(visible.size)
        let seed = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        let customized = NSSize(width: 872, height: 606)
        for dimensions in [NSSize(width: 800, height: 550), NSSize(width: 1040, height: 760),
                           NSSize(width: 1028, height: 748), customized]
        where dimensions.width <= visible.width && dimensions.height <= visible.height {
            NSWindow.removeFrame(usingName: name)
            seed.setFrame(NSRect(origin: visible.origin, size: dimensions), display: false)
            seed.saveFrame(usingName: "CaffeinateDashboard")
            let dashboard = MainWindowController(appState: state, onClose: {})
            let window = dashboard.window!
            let custom = dimensions == customized
            precondition(window.frame.size == (custom ? dimensions : expected),
                         "Legacy frame \(dimensions) restored as \(window.frame)")
            precondition(visible.contains(window.frame))
            if custom { precondition(window.frame.origin == seed.frame.origin) }
            // An explicit resize to the old minimum must survive a second launch.
            let minimum = dashboard.windowWillResize(window, to: .zero)
            precondition(minimum == MainWindowController.dashboardMinimum)
            precondition(dashboard.windowWillResize(window, to: expected) == expected)
            window.setFrame(NSRect(origin: visible.origin, size: minimum), display: false)
            window.saveFrame(usingName: name)
            window.setFrameAutosaveName("")
            let reopened = MainWindowController(appState: state, onClose: {})
            precondition(reopened.window?.frame.size == MainWindowController.dashboardMinimum,
                         "Manual resize was lost: \(String(describing: reopened.window?.frame))")
            reopened.window?.setFrameAutosaveName("")
        }
        print("Dashboard defaults, migration and manual resize verified")
    }

    /// Use the native button cell without registering any items in the user's menu bar.
    static func statusIcons(dark: Bool) throws {
        let modes: [AwakeMode?] = [.off, .standard, .clamshellShield, nil, .clamshellShield]
        let width = MenuBarIcon.width
        let height: CGFloat = 30
        let frame = NSRect(x: 0, y: 0, width: width * CGFloat(modes.count) + 12, height: height)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = .init(named: dark ? .darkAqua : .aqua)
        let strip = NSView(frame: frame)
        window.contentView = strip
        for (index, mode) in modes.enumerated() {
            let alert = index == modes.count - 1
            let button = NSStatusBarButton(frame: NSRect(x: CGFloat(index) * width, y: 0,
                                                        width: alert ? width + 12 : width, height: height))
            MenuBarIcon.configure(button, mode: mode, hasAlert: alert)
            precondition(button.image?.isTemplate == true && button.title == (alert ? "!" : ""))
            strip.addSubview(button)
        }
        try save(strip, dark ? "Status-dark-icons" : "Status-icons")
    }

    /// Reproduce a timer, telemetry and live performance on one panel. Use
    /// the same host throughout so shrinking must also remove the scroller.
    static func verifyPanelHeight(_ state: AppState, language: String) async throws {
        let original = state.layouts.panel
        let sampling = state.performanceEnabled
        defer {
            state.layouts.save(original)
            state.setMonitoring(.performance, enabled: sampling)
        }
        state.setMonitoring(.performance, enabled: true)
        precondition(state.performanceEnabled)
        let now = Date(), instant = ContinuousClock.now
        for offset in stride(from: -118, through: 0, by: 2) {
            state.performance.sample(now: now.addingTimeInterval(Double(offset)), instant: instant + .seconds(offset))
        }
        var layout = WorkspaceLayout(.panel)
        state.layouts.save(layout)
        var reportedHeight: CGFloat = 0
        let panel = MenuBarPopoverView(appState: state, onOpenDashboard: {}, maximumHeight: 900,
                                       onHeightChange: { reportedHeight = $0 })
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.view.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = .init(named: .aqua)
        window.contentViewController = host
        defer { window.close() }

        func hasScrollView(_ view: NSView) -> Bool {
            view is NSScrollView || view.subviews.contains(where: hasScrollView)
        }
        func measure(scrolling: Bool) async throws -> CGFloat {
            try await Task.sleep(for: .milliseconds(150))
            window.setContentSize(host.view.fittingSize)
            host.view.layoutSubtreeIfNeeded()
            precondition(host.view.bounds.width == MenuBarPopoverView.width)
            precondition(ceil(reportedHeight) == host.view.bounds.height)
            precondition(hasScrollView(host.view) == scrolling)
            return host.view.bounds.height
        }
        let compact = try await measure(scrolling: false)
        layout.add(.performance)
        state.layouts.save(layout)
        let full = try await measure(scrolling: false)
        precondition(full > compact && full < 900)
        try save(host.view, "Panel-performance-" + language)
        host.rootView.maximumHeight = full - 48
        let limited = try await measure(scrolling: true)
        precondition(limited == full - 48)
        host.rootView.maximumHeight = 900
        let expanded = try await measure(scrolling: false)
        precondition(expanded == full)
        state.layouts.save(original)
        let restored = try await measure(scrolling: false)
        precondition(restored == compact)
    }

    static func popover(_ state: AppState, _ name: String) async throws {
        let panel = MenuBarPopoverView(appState: state, onOpenDashboard: {})
        let host = NSHostingView(rootView: panel.background(.regularMaterial))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = .init(named: name.contains("-dark-") ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(host.fittingSize)
        precondition(host.bounds.width == MenuBarPopoverView.width)
        try save(host, name)
        window.close()
    }

    static func save(_ view: NSView, _ name: String) throws {
        view.layoutSubtreeIfNeeded()
        view.window?.displayIfNeeded()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: image)
        // Behind-window materials export transparent pixels offscreen.
        // Composite them over a neutral desktop in the requested appearance.
        if let context = NSGraphicsContext(bitmapImageRep: image) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor(white: name.contains("-dark-") ? 0.16 : 0.935, alpha: 1).setFill()
            view.bounds.fill(using: .destinationOver)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let png = image.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try png.write(to: output.appending(path: name + ".png"), options: .atomic)
        print(name, view.bounds.size, "toolbar", view.window?.toolbar?.items.count ?? 0)
    }
}
