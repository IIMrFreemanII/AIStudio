import AIStudioAppCore
import Agent
import AppKit
import ChatKit
import LLMClient
import MetalGraphicsLib
import MGChat
import MGStudios

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Studio agent's floating panel: over AIStudio (and only while it's active), movable and resizable anywhere,
/// remembered where you left it. Its content is one MetalGraphics tree (MGStudios' `StudioPanelView`, kept in step by
/// `StudioPanelBridge`): the header, the agent's chat (MGChat's `ChatSurface`) with its plan, prompt card and gate bar.
package final class StudioPanelWindow: NSPanel, NSWindowDelegate {
    static let pillSize = NSSize(width: 340, height: 52)
    private weak var controller: StudioController?
    /// The frame before folding, put back when unfolded.
    private var unfolded: NSRect?
    private var content: RetainedWindowContent?

    @MainActor
    init(controller: StudioController) {
        self.controller = controller
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 580),
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        title = "Studio Agent"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        minSize = NSSize(width: 320, height: 320)
        collectionBehavior = [.fullScreenAuxiliary]
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        delegate = self
    }

    package override var canBecomeKey: Bool { true }

    /// Esc doesn't close the panel (a panel's default): closing it stops the agent's reply. Its menus still close on Esc.
    package override func cancelOperation(_ sender: Any?) {}

    /// The view the tree draws in (anchors are read through it).
    package var treeView: NSView? { content?.view }

    @MainActor
    func show(_ model: AppModel) {
        let bridge = StudioPanelBridge.ensure(model: model)
        if content == nil {
            let content = RetainedWindowContent(sceneID: "studio-panel", chrome: .translucent) { _ in StudioPanelView(store: .shared, chats: .shared) }
            self.content = content
            contentView = content.view
            if !setFrameUsingName("StudioAgentPanel"), let main = controller?.mainWindow {
                // First time: along the main window's right edge.
                let f = main.frame
                setFrame(NSRect(x: f.maxX - 400, y: f.maxY - 640, width: 380, height: 580), display: false)
            }
            setFrameAutosaveName("StudioAgentPanel")
            // Never taller than the screen it's on (the message field would be out of reach).
            if let screen = (self.screen ?? NSScreen.main)?.visibleFrame, !screen.contains(frame) {
                let h = min(frame.height, screen.height - 20)
                setFrame(NSRect(x: min(max(frame.minX, screen.minX), screen.maxX - frame.width),
                                y: max(screen.minY + 10, min(frame.minY, screen.maxY - h)), width: frame.width, height: h), display: false)
            }
        }
        bridge.panelShown()
        makeKeyAndOrderFront(nil)
    }

    /// Folds to a pill (the current step, and buttons to unfold or stop) and back.
    @MainActor
    func setFolded(_ folded: Bool) {
        if folded {
            unfolded = frame
            minSize = Self.pillSize
            let top = frame.maxY
            setFrame(NSRect(x: frame.minX, y: top - Self.pillSize.height, width: Self.pillSize.width, height: Self.pillSize.height),
                     display: true, animate: !AppModel.isAutomatedRun)
            styleMask.remove(.resizable)
        } else {
            styleMask.insert(.resizable)
            minSize = NSSize(width: 320, height: 320)
            if let f = unfolded {
                setFrame(NSRect(x: frame.minX, y: frame.maxY - f.height, width: f.width, height: f.height), display: true,
                         animate: !AppModel.isAutomatedRun)
            }
        }
    }

    package func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { controller?.panelClosed() }
    }
}

extension StudioController {
    /// What the chosen model can't do here: call tools (then it can only talk) or see images (then you check results).
    func modelNote(_ chat: ChatDocument) -> String {
        guard let model, let key = chat.modelKey, let m = model.llm.model(key) else { return "" }
        if m.toolParser == nil { return "This model can't call tools, so it can only talk: choose one that can." }
        if m.vision != true { return "This model can't see images: it will ask you to check what it makes." }
        return ""
    }

    /// The folded pill's line.
    var pillLine: String {
        if let w = waitingOnUser { return w }
        switch gate.state {
        case .pausedByUser: return "Paused"
        case .awaitingNext(let d): return "Next: " + d
        case .running:
            if let c = caption, isWorking { return c }
            return isWorking ? "Working…" : "Studio Agent"
        }
    }
}
