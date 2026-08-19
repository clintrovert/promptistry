import AppKit
import SwiftUI
import PromptistryKit

/// Promptistry — menu bar clipper for terminal AI prompts.
/// NSStatusItem + floating NSPanel (works on macOS 13+, no dock icon).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var hotKey: HotKey?
    private var keyMonitor: Any?
    private let state = AppState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "text.badge.clock",
                                 accessibilityDescription: "Promptistry") {
                button.image = img
            } else {
                button.title = "PB"  // fallback if the SF Symbol is unavailable
            }
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
        }

        let host = NSHostingView(rootView: PaletteView(state: state) { [weak self] in
            self?.copyAndClose()
        })
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
                        styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                        backing: .buffered, defer: true)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self

        let config = Config.load()
        hotKey = HotKey(spec: config.hotkey) { [weak self] in self?.togglePanel() }

        state.start()

        // First launch: show the palette once so a menu-bar-only app doesn't
        // look like it did nothing.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didShowFirstLaunch") {
            defaults.set(true, forKey: "didShowFirstLaunch")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.showPanel()
            }
        }
    }

    @objc private func statusClicked(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else {
            togglePanel()
        }
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Promptistry", action: #selector(openPanel), keyEquivalent: "")
        menu.addItem(.separator())
        let count = state.toolCounts.reduce(0) { $0 + $1.count }
        let info = NSMenuItem(title: "\(count) prompts archived", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Promptistry", action: #selector(quit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil  // so left-click goes back to the action
    }

    @objc private func openPanel() { showPanel() }

    @objc private func quit() {
        state.shutdown()
        NSApp.terminate(nil)
    }

    private func togglePanel() {
        panel.isVisible ? hidePanel() : showPanel()
    }

    private func showPanel() {
        // Center on the screen containing the mouse.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let screen {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - 280, y: f.midY - 140))
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        state.runSearch()
        installKeyMonitor()
    }

    private func hidePanel() {
        panel.orderOut(nil)
        removeKeyMonitor()
    }

    private func copyAndClose() {
        state.copySelected()
        hidePanel()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }
            switch event.keyCode {
            case 53: // esc
                self.hidePanel()
                return nil
            case 125: // down
                if self.state.selection < self.state.results.count - 1 { self.state.selection += 1 }
                return nil
            case 126: // up
                if self.state.selection > 0 { self.state.selection -= 1 }
                return nil
            case 36 where !event.modifierFlags.contains(.command): // return
                self.copyAndClose()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        hidePanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.shutdown()
    }
}

@main
@MainActor
struct PromptistryMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // menu bar only, no dock icon
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
