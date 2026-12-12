import AppKit
import DuetCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var model: AppModel!

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.action = #selector(toggle)
        statusItem.button?.target = self
        updateIcon(role: .idle, muffled: false)

        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView: PopoverView(model: model))

        model.onIncomingPair = { [weak self] in self?.show() }
        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.show() }
        }
        model.onRoleChange = { [weak self] role, muffled in self?.updateIcon(role: role, muffled: muffled) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.node.stop()
    }

    @objc private func toggle() {
        popover.isShown ? popover.performClose(nil) : show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    /// Anchors to the menu bar icon when it's on screen. Menu bar managers (Ice, Bartender) and a
    /// full menu bar can hide it, so then the same view opens in a panel under the menu bar.
    private func show() {
        NSApp.activate()
        if let button = statusItem.button, let window = button.window, window.isVisible,
           let screen = window.screen, screen.frame.intersects(window.frame), window.frame.minX > screen.frame.minX {
            panel?.orderOut(nil)
            if !popover.isShown { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if let screen = NSScreen.main {
            let size = panel.contentView?.fittingSize ?? NSSize(width: 320, height: 480)
            panel.setFrame(NSRect(x: screen.visibleFrame.maxX - size.width - 12, y: screen.visibleFrame.maxY - size.height - 8,
                                  width: size.width, height: size.height), display: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private var panel: NSPanel?

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480), styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        let host = NSHostingView(rootView: PopoverView(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor), host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor, constant: 18), host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak panel] _ in
            MainActor.assumeIsolated { panel?.orderOut(nil) }
        }
        return panel
    }

    private func updateIcon(role: Role, muffled: Bool) {
        let symbol: String
        switch role {
        case .hosting, .waitingForListeners: symbol = "dot.radiowaves.left.and.right"
        case .listening: symbol = "hifispeaker.2.fill"
        default: symbol = muffled ? "speaker.wave.1" : "hifispeaker.2"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Duet")
        image?.isTemplate = true
        statusItem.button?.image = image
    }
}

if let dir = CommandLine.arguments.firstIndex(of: "--render").map({ CommandLine.arguments[$0 + 1] }) {
    MainActor.assumeIsolated { PreviewRenderer.renderAll(to: dir) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
