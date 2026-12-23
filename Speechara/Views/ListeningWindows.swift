import AppKit
import SwiftUI

/// Bind to the actual SwiftUI scene. Titles can change with branding or language.
struct ListeningWindowAnchor: NSViewRepresentable {
    enum Role { case main, mini }
    let role: Role

    final class Anchor: NSView {
        let role: Role

        init(role: Role) {
            self.role = role
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("Use init(role:)") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            switch role {
            case .main:
                SpeecharaMiniWindowCoordinator.attachMainWindow(window)
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification,
                             NSWindow.didChangeOcclusionStateNotification] {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(mainVisibilityChanged), name: name, object: window
                    )
                }
            case .mini:
                SpeecharaMiniWindowCoordinator.attachMiniWindow(window)
            }
        }

        @objc private func mainVisibilityChanged(_ notification: Notification) {
            if notification.name != NSWindow.didChangeOcclusionStateNotification ||
                !SpeecharaMiniWindowCoordinator.shouldPresentMiniWindow() {
                SpeecharaMiniWindowCoordinator.closeMiniWindow()
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor(role: role) }
    func updateNSView(_ nsView: Anchor, context: Context) {}
}

@MainActor
enum SpeecharaMiniWindowCoordinator {
    private static weak var mainWindow: NSWindow?
    private static weak var miniWindow: NSWindow?
    private static var miniRequested = false

    static func attachMainWindow(_ window: NSWindow) {
        mainWindow = window
        if !shouldPresentMiniWindow() { closeMiniWindow() }
    }

    static func attachMiniWindow(_ window: NSWindow) {
        miniWindow = window
        window.isRestorable = false
        window.level = .floating
        window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
        window.hidesOnDeactivate = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.resizable)
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 420, height: 300)
        window.maxSize = NSSize(width: 960, height: 680)
        // A queued open or scene restoration may complete after the main window returned.
        DispatchQueue.main.async { [weak window] in
            guard let window, miniWindow === window else { return }
            if !miniRequested || !shouldPresentMiniWindow() { closeMiniWindow() }
        }
    }

    static func shouldPresentMiniWindow() -> Bool {
        guard let mainWindow else { return false }
        if mainWindow.isMiniaturized || !mainWindow.isVisible { return true }
        // Even a narrow visible strip counts. Never order out a partially visible window.
        return !mainWindow.occlusionState.contains(.visible)
    }

    static var isMiniWindowVisible: Bool { miniWindow?.isVisible == true }

    static func synchronize(enabled: Bool, listening: Bool, backgroundOnly: Bool,
                            suppressed: Bool, open: () -> Void) {
        guard enabled, listening, !backgroundOnly, !suppressed, shouldPresentMiniWindow() else {
            closeMiniWindow()
            return
        }
        guard !isMiniWindowVisible else { return }
        miniRequested = true
        if let miniWindow {
            miniWindow.orderFrontRegardless()
        } else {
            open()
        }
    }

    static func closeMiniWindow() {
        miniRequested = false
        if isMiniWindowVisible { miniWindow?.orderOut(nil) }
    }

    static func hideAllWindowsForBackgroundMode() {
        closeMiniWindow()
        NSApp.windows.filter(\.isVisible).forEach { $0.orderOut(nil) }
    }

    static func restoreWindowsForUserRequest() {
        closeMiniWindow()
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
    }
}
