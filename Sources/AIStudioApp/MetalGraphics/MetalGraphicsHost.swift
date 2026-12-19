import AppKit
import MetalGraphicsLib
import MGSurfaces
import SwiftUI

// This file imports both UIs, so it names nothing they share (Text, Button, VStack…): only the hosting glue lives here.

/// A MetalGraphics tree as one SwiftUI view: its own window thread draws into it (the migration plan's phase 0
/// spike, question A). `sceneID` names it for automation; `root` builds the tree on that thread.
struct MetalGraphicsHost: NSViewRepresentable {
    let sceneID: String
    let root: @Sendable () -> UIElement

    final class Coordinator {
        var content: RetainedWindowContent?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let root = self.root
        let content = RetainedWindowContent(sceneID: self.sceneID) { _ in root() }
        context.coordinator.content = content
        return content.view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.content?.close()
        coordinator.content = nil
    }
}

/// The Settings window's General tab, drawn by MetalGraphics (`SettingsPanel`, kept in step by `SettingsBridge`).
struct SettingsGeneralTab: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "settings") { SettingsPanel(store: .shared) }
    }
}

/// The rail's MetalGraphics Preview panel.
struct MetalGraphicsPreviewPanel: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "metalgraphics-preview") { PreviewPanel(store: .shared) }
    }
}
