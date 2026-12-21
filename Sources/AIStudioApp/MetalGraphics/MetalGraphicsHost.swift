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
    /// Builds the tree on the window's thread, given the window's scene (its storage, its handle).
    let root: @Sendable (WindowScene) -> UIElement

    final class Coordinator {
        var content: RetainedWindowContent?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let root = self.root
        let content = RetainedWindowContent(sceneID: self.sceneID, chrome: self.chrome) { scene in root(scene) }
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

/// The Settings window: one MetalGraphics tree (`SettingsWindow`: the General and Coding Agent tabs under a segmented
/// tab bar, kept in step by `SettingsBridge` and `AgentSettingsBridge`).
struct SettingsWindowHost: View {
    var body: some View {
        MetalGraphicsHost(sceneID: "settings") { SettingsWindow(scene: $0, store: .shared) }
            .frame(width: 600, height: 720)
            // SwiftUI may keep the view when the window closes: the tree's mount and unmount say so too.
            .onAppear { SettingsWindowStore.shared.request(.opened) }
            .onDisappear { SettingsWindowStore.shared.request(.closed) }
    }
}

/// The Models window, drawn by MetalGraphics (`ModelsPanel`, kept in step by `ModelsBridge`); its Add from Link and
/// Add File sheet is the tree's too (`LibraryAddPanel`, kept by `LibraryAddBridge`), shared with the main window.
struct ModelsWindow: View {
    @SwiftUI.Environment(AppModel.self) private var model

    var body: some View {
        if let bridge = ModelsBridge.current {
            MetalGraphicsHost(sceneID: "models") { _ in ModelsPanel(store: .shared) }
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
        MetalGraphicsHost(sceneID: "prompt-builder", onView: { PromptBuilderBridge.window?.hostView = $0 }) { _ in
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
        MetalGraphicsHost(sceneID: "main", chrome: .translucent, onView: { EditorBridge.canvasView = $0 }) { _ in MainWindow(store: .shared) }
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
