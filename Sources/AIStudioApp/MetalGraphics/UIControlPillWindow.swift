import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib
import MGChat

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The UI-control pill's window (docs/metalgraphics-migration-plan.md, phase 5.11): a borderless, non-activating panel
/// over every Space, its content one MetalGraphics tree (scene `ui-control`, `WindowChrome.transparent`) drawing
/// MGChat's `UIControlPillView`. ChatKit's `UIControlPanel` says when it shows; Stop runs the stop it was given.
@MainActor
final class UIControlPillWindow {
    static let shared = UIControlPillWindow()

    let store = UIControlPillStore.shared
    private var panel: NSPanel?
    private var content: RetainedWindowContent?
    private var stop: (@MainActor () -> Void)?
    /// What Stop did last (for the commands): the app it was shown for.
    private(set) var app = ""
    private(set) var verb = ""

    /// Makes ChatKit's pill this one.
    static func install() {
        UIControlPanel.shared.presenter = (
            show: { app, verb, stop in UIControlPillWindow.shared.show(app: app, verb: verb, stop: stop) },
            hide: { UIControlPillWindow.shared.hide() }
        )
    }

    var shown: Bool { self.panel?.isVisible == true }

    func show(app: String, verb: String, stop: @escaping @MainActor () -> Void) {
        self.app = app
        self.verb = verb
        self.stop = stop
        self.store.setStop { [weak self] in self?.pressStop() }
        put(self.store.model, \.line, "AIStudio is \(verb) \(app)")
        put(self.store.model, \.shown, true)
        let panel = self.panel ?? self.makePanel()
        self.place(panel)
        panel.orderFrontRegardless()
        EditorAnchors.set("ui-control-panel", frame: { [weak panel] in panel?.frame }, window: { [weak panel] in panel })
        EditorAnchors.set("ui-control-stop", frame: { [weak panel] in
            // The Stop button: the pill's right end.
            panel.map { CGRect(x: $0.frame.maxX - 70, y: $0.frame.minY + 4, width: 62, height: $0.frame.height - 8) }
        }, window: { [weak panel] in panel })
    }

    func hide() {
        put(self.store.model, \.shown, false)
        self.panel?.orderOut(nil)
        EditorAnchors.remove("ui-control-panel")
        EditorAnchors.remove("ui-control-stop")
    }

    /// Stop: what the pill was given (it ends the reply, which hides the pill).
    func pressStop() {
        guard self.shown else { return }
        self.stop?()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let content = RetainedWindowContent(sceneID: "ui-control", chrome: .transparent) { _ in UIControlPillView(store: .shared) }
        panel.contentView = content.view
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        self.panel = panel
        self.content = content
        return panel
    }

    /// Horizontally centred, 8 pt below the top of the main screen's usable area, as wide as its line.
    private func place(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        // The pill's parts: the dot, the line (the theme's footnote, a monospaced face), Stop, the padding.
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let line = (self.store.model.line as NSString).size(withAttributes: [.font: font]).width
        let size = CGSize(width: ceil(line) + 130, height: 38)
        let f = screen.visibleFrame
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - 8 - size.height, width: size.width, height: size.height),
                       display: true)
    }
}
