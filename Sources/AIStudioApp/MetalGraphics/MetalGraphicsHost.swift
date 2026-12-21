import AppKit
import ChatKit
import MetalGraphicsLib
import MGChat
import MGStudios
import MGSurfaces
import SwiftUI

// This file imports both UIs, so it names nothing they share (Text, Button, VStack…): only the hosting glue lives here.

/// A MetalGraphics tree as one SwiftUI view: its own window thread draws into it (the migration plan's phase 0
/// spike, question A). `sceneID` names it for automation; `root` builds the tree on that thread.
struct MetalGraphicsHost: NSViewRepresentable {
    let sceneID: String
    /// `.translucent` for a tree that draws the window's title bar row (the main window).
    var chrome: WindowChrome = .standard
    /// Told the AppKit view the tree draws into, once it is made.
    var onView: ((NSView) -> Void)? = nil
    let root: @Sendable () -> UIElement

    final class Coordinator {
        var content: RetainedWindowContent?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let root = self.root
        let content = RetainedWindowContent(sceneID: self.sceneID, chrome: self.chrome) { _ in root() }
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

/// The Models window, drawn by MetalGraphics (`ModelsPanel`, kept in step by `ModelsBridge`); its Add from Link and
/// Add File sheet is the tree's too (`LibraryAddPanel`, kept by `LibraryAddBridge`), shared with the main window.
struct ModelsWindow: View {
    @SwiftUI.Environment(AppModel.self) private var model

    var body: some View {
        if let bridge = ModelsBridge.current {
            MetalGraphicsHost(sceneID: "models") { ModelsPanel(store: .shared) }
                .frame(minWidth: 620, minHeight: 560)
                .onAppear { bridge.windowOpened() }
        }
    }
}

/// The Prompt Builder window (Generate ▸ Prompt Builder…), drawn by MetalGraphics (`PromptBuilderPanel`, kept in step
/// by `PromptBuilderBridge.window`): pick the model, copy the result or refine it in a chat. The draft is kept between
/// launches.
struct PromptBuilderWindow: View {
    @SwiftUI.Environment(AppModel.self) private var model

    var body: some View {
        let _ = PromptBuilderBridge.ensure(model: model)
        MetalGraphicsHost(sceneID: "prompt-builder", onView: { PromptBuilderBridge.window?.hostView = $0 }) {
            PromptBuilderPanel(store: .window)
        }
        .frame(minWidth: 880, minHeight: 600)
        .onAppear { PromptBuilderBridge.window?.windowOpened() }
        .onDisappear { PromptBuilderBridge.window?.windowClosed() }
    }
}

/// The main window under its title bar: one MetalGraphics tree (`MainWindow`, kept in step by `MainWindowBridge`) with
/// the canvas, the results, the inspector, the sidebar's panels, and the SwiftUI not moved yet in native views.
struct MainWindowHost: View {
    @SwiftUI.Environment(AppModel.self) private var model
    @SwiftUI.Environment(ModelStore.self) private var store

    var body: some View {
        let _ = MainWindowBridge.ensure(model: model, modelStore: store)
        MetalGraphicsHost(sceneID: "main", chrome: .translucent, onView: { EditorBridge.canvasView = $0 }) { MainWindow(store: .shared) }
            // Under the title bar too: the tree draws its row, with the traffic lights on it.
            .ignoresSafeArea()
            .onAppear {
                MainWindowBridge.current?.mirror()
                EditorBridge.current?.mirror()
                InspectorBridge.current?.mirror()
                ResultsBridge.current?.mirror()
            }
    }
}


/// A chat drawn by MetalGraphics inside a SwiftUI view (the 3D object's workspace): its own tree, mirrored by
/// `ChatBridge` while it is on screen.
struct ChatSurfaceHostView: View {
    let doc: ChatDocument

    var body: some View {
        let id = self.doc.id.uuidString
        MetalGraphicsHost(sceneID: "chat-" + id, onView: { view in ChatBridge.current?.attachView(view, chat: doc) }) {
            ChatSurface(chat: ChatSurfaceStore.shared.chat(id), compact: true)
        }
        .onAppear { ChatBridge.current?.attach(doc) }
        .onDisappear { ChatBridge.current?.detach(doc) }
    }
}

/// A 3D model in a SwiftUI file preview (the coding chat's Files pane): MetalGraphics' viewer ("file") in a tree of
/// its own, kept on the file by `Viewer3DBridge` while it is on screen.
struct Model3DFileHostView: View {
    let url: URL

    var body: some View {
        MetalGraphicsHost(sceneID: "model3d-file") { Model3DPane(id: Viewer3DBridge.file) }
            .onAppear { Viewer3DBridge.current?.show(url, in: Viewer3DBridge.file) }
            .onDisappear { Viewer3DBridge.current?.show(nil, in: Viewer3DBridge.file) }
    }
}
