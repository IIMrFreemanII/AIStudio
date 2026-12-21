import AIStudioLibrary
import MGDesign
import MovieStudio
import SwiftUI
import UniformTypeIdentifiers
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
        // SwiftUI sheets and alerts drawn over it. The character sheets and the Prompt Builder's are the tree's
        // (MGStudios, phases 5.6 and 5.9).
        Group { if snapshot { SnapshotWindow() } else { MainWindowHost() } }
        .background { if let chat = model.activeChat, chat.isCoding { CreatePRSheetHost(doc: chat) } }
        .navigationTitle(model.active.name + (model.active.isDirty ? " — Edited" : ""))
        .task { if model.autoloadModel { model.preloadModel(atLaunch: true) } }
        .task { model.llm.start() }
        .mgPresentationHost(model.presenter)
    }
}

/// A coding chat's Create Pull Request sheet (the side panel's and the header's PR buttons set `prSheet`): the chat is
/// the window tree's, the sheet SwiftUI's, on the window.
private struct CreatePRSheetHost: View {
    @Environment(AppModel.self) private var model
    let doc: ChatDocument

    var body: some View {
        Color.clear
            .mgSheet("create-pr-\(doc.id)", item: Binding(get: { doc.prSheet }, set: { doc.prSheet = $0 })) { _ in
                CreatePRSheet(doc: doc).environment(model.chatsModel)
            }
    }
}
