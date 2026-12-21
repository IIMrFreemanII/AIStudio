import SwiftUI

/// The main window: one MetalGraphics tree (phase 4.7), its title bar row included. Its sheets, alerts and file picker
/// are the tree's: the character sheets and the Prompt Builder's (MGStudios, phases 5.6 and 5.9), a chat's (MGChat's
/// `ChatSheets`, phase 5.5), model code's alerts and the in-app file picker (phase 5.11).
struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        MainWindowHost()
            .navigationTitle(model.active.name + (model.active.isDirty ? " — Edited" : ""))
            .task { if model.autoloadModel { model.preloadModel(atLaunch: true) } }
            .task { model.llm.start() }
    }
}
