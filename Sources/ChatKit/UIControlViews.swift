import AppKit
import Agent
import MGDesign
import SwiftUI
import UIControl

/// The pill over every Space while the agent uses or records another app: what it is doing and a Stop button, so the
/// user can take back the mouse and keyboard at any moment.
@MainActor
final class UIControlPanel {
    static let shared = UIControlPanel()
    private var panel: NSPanel?
    private var host: NSHostingView<UIControlPill>?

    /// Shows the pill ("AIStudio is controlling <app>", or `verb` "recording"); `stop` ends the reply.
    func show(app: String, verb: String = "controlling", stop: @escaping () -> Void) {
        let pill = UIControlPill(app: app, verb: verb, stop: stop)
        if let panel, let host {
            host.rootView = pill
            place(panel, host)
            panel.orderFrontRegardless()
            return
        }
        let host = NSHostingView(rootView: pill)
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.contentView = host
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        self.panel = panel
        self.host = host
        place(panel, host)
        panel.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    /// Horizontally centred, 8 pt below the top of the main screen's usable area.
    private func place(_ panel: NSPanel, _ host: NSHostingView<UIControlPill>) {
        let size = host.fittingSize
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let f = screen.visibleFrame
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - 8 - size.height, width: size.width, height: size.height),
                       display: true)
    }
}

struct UIControlPill: View {
    let app: String
    let verb: String
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            MGStateDot(kind: .busy)
            Text("AIStudio is \(verb) \(app)").font(.mgFootnote).foregroundStyle(MG.label).lineLimit(1)
            Button("Stop", action: stop)
                .buttonStyle(.mg(.bordered)).controlSize(.small)
                .mgTestAnchor("ui-control-stop")
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .environment(\.mgGlassBlending, .behindWindow)
        .mgGlass(.floatingPanel, in: Capsule())
        .fixedSize()
        .padding(4)
        .mgTestAnchor("ui-control-panel")
    }
}
