import AIStudioLibrary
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
        // The whole window, its title bar row included: one MetalGraphics tree (phase 4.7). Its sheets, alerts and
        // file picker are the tree's: the character sheets and the Prompt Builder's (MGStudios, phases 5.6 and 5.9),
        // a chat's (MGChat's `ChatSheets`, phase 5.5), model code's alerts and the in-app file picker (phase 5.11).
        Group { if snapshot { SnapshotWindow() } else { MainWindowHost() } }
        .navigationTitle(model.active.name + (model.active.isDirty ? " — Edited" : ""))
        .task { if model.autoloadModel { model.preloadModel(atLaunch: true) } }
        .task { model.llm.start() }
    }
}
