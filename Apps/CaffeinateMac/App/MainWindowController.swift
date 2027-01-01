import AppKit
import SwiftUI

/// AppKit `NSWindowController` managing the main macOS Dashboard / Pairing / Diagnostics window.
/// Switches app activation policy to `.regular` while visible and returns to `.accessory` when closed.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void
    private let minimumFrameSize: NSSize
    static let dashboardMinimum = NSSize(width: 800, height: 550)
    static let dashboardFrameName = "CaffeinateDashboard.v2"

    static func dashboardSize(in visible: NSSize) -> NSSize {
        NSSize(width: min(visible.width, 1360, max(dashboardMinimum.width, (visible.width * 0.85).rounded())),
               height: min(visible.height, 920, max(dashboardMinimum.height, (visible.height * 0.90).rounded())))
    }

    convenience init(appState: AppState, onClose: @escaping () -> Void) {
        let size = NSScreen.main.map { Self.dashboardSize(in: $0.visibleFrame.size) } ?? NSSize(width: 1200, height: 820)
        self.init(content: DashboardWindowView(appState: appState), size: size,
                  minimum: Self.dashboardMinimum, onClose: onClose)
    }

    init<Content: View>(content: Content, size: NSSize, minimum: NSSize, rememberFrame: Bool = true, onClose: @escaping () -> Void) {
        self.onClose = onClose
        self.minimumFrameSize = minimum
        let hostingController = NSHostingController(rootView: content)
        // The detail pane scrolls. A long localized label must not become
        // a minimum window height or override the user's saved size.
        hostingController.sizingOptions = []

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Caffeinate"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentViewController = hostingController
        // Installing a hosting controller can shrink the window to its minimum.
        // Apply the requested frame after installation, before AppKit restores it.
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.center()
        if rememberFrame {
            if content is DashboardWindowView {
                Self.restoreDashboard(window)
            } else {
                window.setFrameAutosaveName("CaffeinateServiceControls")
            }
        }

        super.init(window: window)
        window.delegate = self
    }

    // SwiftUI can reset NSWindow.minSize as its unified toolbar attaches.
    // Apply the minimum to interactive frame resizes, including the title bar.
    func windowWillResize(_ sender: NSWindow, to proposed: NSSize) -> NSSize {
        let available = sender.screen?.visibleFrame.size ?? minimumFrameSize
        return NSSize(width: max(proposed.width, min(minimumFrameSize.width, available.width)),
                      height: max(proposed.height, min(minimumFrameSize.height, available.height)))
    }

    private static func restoreDashboard(_ window: NSWindow) {
        // Import a custom legacy frame intact. Only expand the former initial
        // sizes once, so choosing a small window afterwards still sticks.
        if !window.setFrameUsingName(dashboardFrameName),
           window.setFrameUsingName("CaffeinateDashboard"),
           [dashboardMinimum, NSSize(width: 1040, height: 760), NSSize(width: 1028, height: 748)].contains(window.frame.size),
           let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let size = dashboardSize(in: visible.size)
            let origin = NSPoint(
                x: min(visible.maxX - size.width, max(visible.minX, (window.frame.midX - size.width / 2).rounded())),
                y: min(visible.maxY - size.height, max(visible.minY, (window.frame.midY - size.height / 2).rounded()))
            )
            window.setFrame(NSRect(origin: origin, size: size), display: false)
        }
        window.setFrameAutosaveName(dashboardFrameName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndActivate() {
        NSApp.setActivationPolicy(.regular)
        showWindow(nil)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onClose()
    }
}
