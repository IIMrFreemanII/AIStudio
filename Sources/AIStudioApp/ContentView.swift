import AIStudioLibrary
import MGDesign
import MovieStudio
import SwiftUI
import UniformTypeIdentifiers
import Characters
import StudioUI
import ChatKit
import NodesRemote
import Object3DChats

/// The main window: icon rail and panel on the left, the graph (or a chat) and the results pane in the middle,
/// the inspector on the right, and the full-window viewer on top when it's open.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    /// The snapshot tool's render: the SwiftUI the tree hosts, laid out (`SnapshotWindow`), for the tree.
    var snapshot = false

    var body: some View {
        @Bindable var model = model
        // The whole window, its title bar row included: one MetalGraphics tree (phase 4.7), with the window's
        // SwiftUI sheets and alerts drawn over it.
        Group { if snapshot { SnapshotWindow() } else { MainWindowHost() } }
        .overlay {
            if model.chatViewer != nil { ChatMediaViewer().transition(.opacity) }
        }
        .navigationTitle(model.active.name + (model.active.isDirty ? " — Edited" : ""))
        .task { if model.autoloadModel { model.preloadModel(atLaunch: true) } }
        .mgSheet("character-gallery", isPresented: $model.showCharacterGallery) { CharacterGallery() }
        .mgSheet("character-editor", item: $model.editingCharacter) { e in CharacterEditor(edit: e) }
        .mgSheet("character-creator", item: $model.creatingCharacter) { e in CharacterCreator(edit: e) }
        .mgSheet("character-memory", item: $model.memoryCharacter) { r in CharacterMemoryView(characterID: r.id) }
        .mgSheet("prompt-builder", item: $model.promptBuilderTarget) { target in PromptBuilderSheet(target: target) }
        .mgSheet("llm-add", item: $model.llmAddRequest) { r in LLMAddSheet(request: r) }
        .mgSheet("llm-settings", item: $model.llmSettingsRequest) { r in LLMSettingsSheet(request: r) }
        .task { model.llm.start() }
        .mgPresentationHost(model.presenter)
    }
}
