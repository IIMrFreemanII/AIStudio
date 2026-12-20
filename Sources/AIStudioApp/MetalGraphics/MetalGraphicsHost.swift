import AppKit
import MetalGraphicsLib
import MGSurfaces
import SwiftUI

// This file imports both UIs, so it names nothing they share (Text, Button, VStack…): only the hosting glue lives here.

/// A MetalGraphics tree as one SwiftUI view: its own window thread draws into it (the migration plan's phase 0
/// spike, question A). `sceneID` names it for automation; `root` builds the tree on that thread.
struct MetalGraphicsHost: NSViewRepresentable {
    let sceneID: String
    /// Told the AppKit view the tree draws into, once it is made.
    var onView: ((NSView) -> Void)? = nil
    let root: @Sendable () -> UIElement

    final class Coordinator {
        var content: RetainedWindowContent?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let root = self.root
        let content = RetainedWindowContent(sceneID: self.sceneID) { _ in root() }
        context.coordinator.content = content
        self.onView?(content.view)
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

/// The Models window, drawn by MetalGraphics (`ModelsPanel`, kept in step by `ModelsBridge`). The Add from Link and
/// Add File sheet stays SwiftUI (`LibraryAddSheet`, which the main window's LoRA picker shows too): the bridge asks for
/// it, and this host shows it.
struct ModelsWindow: View {
    @SwiftUI.Environment(AppModel.self) private var model
    @SwiftUI.Environment(ModelStore.self) private var store

    var body: some View {
        if let bridge = ModelsBridge.current {
            ModelsWindowContent(bridge: bridge, library: store.library)
                .environment(model)
                .onAppear { bridge.windowOpened() }
        }
    }
}

private struct ModelsWindowContent: View {
    @SwiftUI.Bindable var bridge: ModelsBridge
    let library: LinkLibrary

    var body: some View {
        MetalGraphicsHost(sceneID: "models") { ModelsPanel(store: .shared) }
            .frame(minWidth: 620, minHeight: 560)
            .mgSheet("library-add", item: $bridge.addRequest) { r in LibraryAddSheet(request: r, library: library) }
    }
}

/// The Servers panel's server list, drawn by MetalGraphics (`ServersPanel`, kept in step by `ServersBridge`).
/// `ServersRailPanel` holds it beside ChatKit's language models.
struct ServersListHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "servers") { ServersPanel(store: .shared) }
    }
}

/// The sidebar's Queue panel, drawn by MetalGraphics (`QueuePanel`, kept in step by `QueueBridge`).
struct QueuePanelHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "queue") { QueuePanel(store: .shared) }
    }
}

/// The sidebar's Presets panel, drawn by MetalGraphics (`PresetsPanel`, kept in step by `PresetsBridge`).
struct PresetsPanelHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "presets") { PresetsPanel(store: .shared) }
    }
}

/// The sidebar's Assets panel, drawn by MetalGraphics (`AssetsPanel`, kept in step by `AssetsBridge`).
struct AssetsPanelHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "assets") { AssetsPanel(store: .shared) }
            .onAppear { AssetsBridge.current?.appeared() }
    }
}

/// The sidebar's Workflows panel, drawn by MetalGraphics (`WorkflowsPanel`, kept in step by `WorkflowsBridge`).
struct WorkflowsPanelHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "workflows") { WorkflowsPanel(store: .shared) }
            .onAppear { WorkflowsBridge.current?.appeared() }
    }
}

/// The sidebar's Node Library, drawn by MetalGraphics (`NodeLibraryPanel`, kept in step by `NodeLibraryBridge`).
struct NodeLibraryPanelHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "nodes") { NodeLibraryPanel(store: .shared) }
    }
}

/// The main window's MetalGraphics sheets (the preset gallery, Save as Preset), until the window itself moves: a point
/// in the window whose tree presents them in AppKit sheets on it, and draws nothing.
struct MainSheetsHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "main-sheets") { PresetSheets(store: .shared) }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
    }
}

/// The rail's MetalGraphics Preview panel.
struct MetalGraphicsPreviewPanel: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "metalgraphics-preview") { PreviewPanel(store: .shared) }
    }
}

/// The workflow editor's canvas, drawn by MetalGraphics (`GraphCanvas`, kept in step by `EditorBridge`).
struct GraphCanvasHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "editor", onView: { EditorBridge.canvasView = $0 }) { GraphCanvas(store: .shared) }
            .onAppear { EditorBridge.current?.mirror() }
    }
}

/// The main window's inspector, drawn by MetalGraphics (`InspectorPanel`, kept in step by `InspectorBridge`).
struct InspectorHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "inspector") { InspectorPanel(store: .shared) }
            .onAppear { InspectorBridge.current?.mirror() }
    }
}

/// The results pane under the canvas, drawn by MetalGraphics (`ResultsPanel`, kept in step by `ResultsBridge`). A 3D
/// model is the SwiftUI viewer's, laid over it until the window moves (phase 4.7).
struct ResultsHost: View {
    @SwiftUI.Environment(AppModel.self) private var model

    var body: some View {
        let doc = model.active
        MetalGraphicsHost(sceneID: "results") { ResultsPanel(store: .shared) }
            .onAppear { ResultsBridge.current?.mirror() }
            .overlay {
                if doc.previewImage == nil, let url = doc.displayedMediaURL, doc.displayedMediaKind == .model3d {
                    MediaCanvas(url: url, kind: .model3d).id(url).padding(.top, 32)
                }
            }
    }
}

/// The full-window viewer, drawn by MetalGraphics (`ViewerPanel`, kept in step by `ResultsBridge`), over the window
/// until it moves (phase 4.7); it takes the keyboard when it opens. A 3D model is the SwiftUI viewer's, over it.
struct ViewerHost: View {
    @SwiftUI.Environment(AppModel.self) private var model

    var body: some View {
        MetalGraphicsHost(sceneID: "viewer", onView: { view in
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }) { ViewerPanel(store: .shared) }
            .onAppear { ResultsBridge.current?.mirror() }
            .overlay {
                if let r = model.viewerResult, r.kind == .model3d, let url = r.url {
                    MediaCanvas(url: url, kind: .model3d).id(url).padding(.vertical, 64).padding(.horizontal, 40)
                }
            }
    }
}
