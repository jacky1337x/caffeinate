import AppKit
import Observation
import SwiftUI
import CaffeinateCore

/// Keep the button and popover anchor stationary when the awake mode changes.
@MainActor
enum MenuBarIcon {
    static let width: CGFloat = 36

    static func symbol(for mode: AwakeMode) -> String {
        // The checkmark badge extends beyond the shield's alignment rectangle.
        mode == .clamshellShield ? "shield.lefthalf.filled" : CaffeinateTheme.symbol(for: mode)
    }

    static func configure(_ button: NSStatusBarButton, mode: AwakeMode?, hasAlert: Bool = false) {
        let name = mode.map(symbol(for:)) ?? "questionmark.circle"
        // SF Symbols sizes are typographic. The narrow shield needs a larger
        // point size to have the same visual weight as the wider cup.
        let size: CGFloat = mode == .clamshellShield ? 15.5 : 14
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Caffeinate")?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        image?.isTemplate = true
        button.image = image
        button.title = hasAlert ? "!" : ""
        button.imagePosition = hasAlert ? .imageLeading : .imageOnly
    }
}

/// Pure AppKit `NSStatusItem` + `NSPopover` + right-click quick `NSMenu` controller.
@MainActor
final class StatusBarController: NSObject {
    private let appState: AppState
    private let onOpenDashboard: () -> Void
    private let onQuit: () -> Void

    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var eventMonitor: Any?
    private lazy var hosting = NSHostingController(rootView: MenuBarPopoverView(
        appState: appState,
        onOpenDashboard: { [weak self] in
            self?.closePopover()
            self?.onOpenDashboard()
        },
        onHeightChange: { [weak self] in self?.resizePanel(to: $0) }
    ))

    init(
        appState: AppState,
        onOpenDashboard: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.appState = appState
        self.onOpenDashboard = onOpenDashboard
        self.onQuit = onQuit

        self.statusItem = NSStatusBar.system.statusItem(withLength: MenuBarIcon.width)
        self.popover = NSPopover()
        super.init()

        setupPopover()
        setupButton()
        observeStateChanges()
    }

    func invalidate() {
        closePopover()
        NotificationCenter.default.removeObserver(self)
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            updatePanelSize()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            installOutsideClickMonitor()
        }
    }

    func closePopover() {
        popover.performClose(nil)
        removeOutsideClickMonitor()
    }

    // MARK: - Setup

    private func setupPopover() {
        popover.behavior = .transient
        popover.animates = true

        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func screenParametersChanged() {
        if popover.isShown { updatePanelSize() }
    }

    private func updatePanelSize() {
        // A status item can be opened on a different display each time.
        // visibleFrame already excludes the menu bar and Dock. Leave room
        // for the popover arrow and a small gap at the bottom.
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        let limit = screen.map { max(1, floor($0.visibleFrame.height) - 24) }
        if hosting.rootView.maximumHeight != limit { hosting.rootView.maximumHeight = limit }
        resizePanel(to: hosting.view.fittingSize.height)
    }

    // A timer or the layout editor can change the intrinsic height while the
    // popover is visible. Keep the optional scroll region inside SwiftUI.
    private func resizePanel(to height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        let size = NSSize(width: MenuBarPopoverView.width, height: ceil(height))
        if popover.contentSize != size { popover.contentSize = size }
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusItemClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusButtonAppearance()
    }

    private func observeStateChanges() {
        withObservationTracking {
            _ = appState.awakeMode
            _ = appState.activity.alerts
            _ = appState.isVirtualDisplayActive
            _ = appState.telemetry.systemSleepDisabled
            _ = appState.telemetry.isClamshellClosed
            _ = appState.connectedPeers.count
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateStatusButtonAppearance()
                self?.observeStateChanges()
            }
        }
    }

    private func updateStatusButtonAppearance() {
        guard let button = statusItem.button else { return }
        let alert = appState.activity.alerts.first
        statusItem.length = alert == nil ? MenuBarIcon.width : NSStatusItem.variableLength
        MenuBarIcon.configure(button, mode: appState.awakeMode, hasAlert: alert != nil)

        var tip = "Caffeinate — \(appState.awakeMode.displayName)"
        if appState.isVirtualDisplayActive {
            tip += String(localized: " · Virtual display connected")
        }
        if appState.telemetry.systemSleepDisabled == true {
            tip += " · SleepDisabled"
        }
        if !appState.connectedPeers.isEmpty {
            tip += String(localized: " · Connected iOS devices: \(String(appState.connectedPeers.count))")
        }
        if let alert { tip += " · " + alert.title }
        button.toolTip = tip
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            closePopover()
            showContextMenu(anchor: sender)
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showContextMenu(anchor: NSStatusBarButton) {
        let menu = NSMenu()

        let shieldItem = NSMenuItem(title: String(localized: "Clamshell Shield (Recommended)"), action: #selector(selectClamshellShield), keyEquivalent: "")
        shieldItem.target = self
        shieldItem.state = appState.awakeMode == .clamshellShield ? .on : .off
        menu.addItem(shieldItem)

        let stdItem = NSMenuItem(title: String(localized: "Keep Awake"), action: #selector(selectStandard), keyEquivalent: "")
        stdItem.target = self
        stdItem.state = appState.awakeMode == .standard ? .on : .off
        menu.addItem(stdItem)

        let offItem = NSMenuItem(title: String(localized: "Turn Off Keep Awake"), action: #selector(selectOff), keyEquivalent: "")
        offItem.target = self
        offItem.state = appState.awakeMode == .off ? .on : .off
        menu.addItem(offItem)

        menu.addItem(.separator())

        let lockItem = NSMenuItem(title: String(localized: "Lock Screen"), action: #selector(triggerLockScreen), keyEquivalent: "l")
        lockItem.target = self
        menu.addItem(lockItem)

        let dashItem = NSMenuItem(title: String(localized: "Open Dashboard and Pairing…"), action: #selector(openDashboardAction), keyEquivalent: ",")
        dashItem.target = self
        menu.addItem(dashItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit Caffeinate"), action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        anchor.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func selectClamshellShield() { appState.setAwakeMode(.clamshellShield) }
    @objc private func selectStandard() { appState.setAwakeMode(.standard) }
    @objc private func selectOff() { appState.setAwakeMode(.off) }
    @objc private func triggerLockScreen() { appState.lockScreen() }
    @objc private func openDashboardAction() { onOpenDashboard() }
    @objc private func quitAction() { onQuit() }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}
