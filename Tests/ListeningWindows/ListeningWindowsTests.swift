import AppKit

@main
struct ListeningWindowsTests {
    typealias Coordinator = SpeecharaMiniWindowCoordinator

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let main = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 120),
                            styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        main.title = "Speechara Voice Preview"
        main.level = .floating
        main.center()
        main.orderFrontRegardless()
        let mini = NSWindow(contentRect: NSRect(x: 24, y: 24, width: 420, height: 300),
                            styleMask: [.titled], backing: .buffered, defer: false)
        mini.title = "Прослушивание"
        main.isReleasedWhenClosed = false
        mini.isReleasedWhenClosed = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            print("FAIL window event timeout")
            exit(1)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            precondition(!Coordinator.shouldPresentMiniWindow(), "Unattached scene is unknown")
            main.contentView = ListeningWindowAnchor.Anchor(role: .main)
            var opens = 0
            @MainActor func sync(enabled: Bool = true, listening: Bool = true,
                      background: Bool = false, suppressed: Bool = false) {
                Coordinator.synchronize(enabled: enabled, listening: listening, backgroundOnly: background,
                                        suppressed: suppressed) { opens += 1 }
            }
            precondition(main.isVisible && main.occlusionState.contains(.visible))
            sync()
            precondition(opens == 0 && !Coordinator.shouldPresentMiniWindow())
            main.title = "Changed title"
            sync()
            precondition(opens == 0)
            print("PASS visible main, preview title, changed title and missing window")

            // Keep a strip narrower than the old sampling grid could detect.
            let cover = NSWindow(contentRect: main.frame, styleMask: .borderless, backing: .buffered, defer: false)
            cover.level = NSWindow.Level(rawValue: main.level.rawValue + 1)
            cover.isOpaque = true
            cover.backgroundColor = NSColor(white: 0.25, alpha: 1)
            cover.hasShadow = false
            var partial = main.frame
            partial.size.width -= 6
            cover.setFrame(partial, display: true)
            cover.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(300))
            sync()
            precondition(main.occlusionState.contains(.visible) && opens == 0)
            cover.setFrame(main.frame.insetBy(dx: -36, dy: -36), display: true)
            for _ in 0..<30 where main.occlusionState.contains(.visible) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            precondition(!main.occlusionState.contains(.visible) && Coordinator.shouldPresentMiniWindow(),
                         "key=\(main.isKeyWindow) visible=\(main.occlusionState.contains(.visible)) front=\(cover.isVisible) bounds=\(cover.frame.contains(main.frame))")
            cover.orderOut(nil)
            try? await Task.sleep(for: .milliseconds(300))
            precondition(!Coordinator.shouldPresentMiniWindow())
            print("PASS 6pt strip, full coverage and uncover")

            main.orderOut(nil)
            sync(enabled: false)
            sync(listening: false)
            sync(background: true)
            sync(suppressed: true)
            precondition(opens == 0)
            sync()
            precondition(opens == 1)
            // Restore before SwiftUI finishes creating the requested mini scene.
            main.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(200))
            sync()
            mini.contentView = ListeningWindowAnchor.Anchor(role: .mini)
            mini.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(150))
            precondition(main.isVisible && !mini.isVisible)
            print("PASS disabled, stopped, background, language change and delayed creation")

            main.orderOut(nil)
            sync()
            sync()
            precondition(mini.isVisible && !main.isVisible && opens == 1)
            sync(listening: false)
            precondition(!mini.isVisible)
            sync()
            precondition(mini.isVisible)
            Coordinator.hideAllWindowsForBackgroundMode()
            sync(background: true)
            precondition(!mini.isVisible && !main.isVisible)
            Coordinator.restoreWindowsForUserRequest()
            try? await Task.sleep(for: .milliseconds(250))
            precondition(main.isVisible && !mini.isVisible)
            print("PASS hidden main, repeated sync, stop, hide completely and expand")

            cover.orderFrontRegardless()
            for _ in 0..<30 where main.occlusionState.contains(.visible) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            sync()
            precondition(mini.isVisible && !main.occlusionState.contains(.visible))
            cover.setFrame(partial, display: true)
            for _ in 0..<30 where mini.isVisible {
                try? await Task.sleep(for: .milliseconds(50))
            }
            precondition(!mini.isVisible && main.occlusionState.contains(.visible))
            cover.orderOut(nil)
            print("PASS mini dismissed when only a strip of the main window returns")

            main.miniaturize(nil)
            try? await Task.sleep(for: .milliseconds(550))
            sync()
            precondition(main.isMiniaturized && mini.isVisible)
            main.deminiaturize(nil)
            try? await Task.sleep(for: .milliseconds(550))
            precondition(!main.isMiniaturized && !mini.isVisible)
            print("PASS minimize and immediate mini dismissal on restore")
            print("AppKit automatic appearance:", main.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])!.rawValue)
            main.orderOut(nil)
            exit(0)
        }
        app.run()
    }
}
