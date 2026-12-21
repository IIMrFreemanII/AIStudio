import AIStudioLibrary
import Foundation

// This file names no UI: it makes the bridges between the main-actor models and the trees' stores.

/// Every bridge between the app's models and the trees' `@Model` stores (docs/metalgraphics-migration-plan.md ▸ State
/// bridge), made once, in the shell's `setup`, before the menu bar and the first window: a tree finds its store
/// filled when it is built, and the launch hooks find every bridge whether a window opens or not (`--headless`).
@MainActor
package enum Bridges {
    /// Hands the model its store, then makes each bridge, in an order where none needs one made after it.
    package static func install(model: AppModel, store: ModelStore) {
        model.store = store
        store.adopt(model.modelPath)
        TabsBridge.current = TabsBridge(model: model)
        SettingsBridge.current = SettingsBridge(model: model)
        AgentSettingsBridge.ensure(model: model)
        ModelsBridge.current = ModelsBridge(model: model, modelStore: store)
        ServersBridge.current = ServersBridge(model: model)
        QueueBridge.current = QueueBridge(model: model)
        PresetsBridge.current = PresetsBridge(model: model)
        AssetsBridge.current = AssetsBridge(model: model)
        WorkflowsBridge.current = WorkflowsBridge(model: model)
        SessionsBridge.current = SessionsBridge(model: model)
        LanguageModelsBridge.current = LanguageModelsBridge(model: model)
        CharactersBridge.current = CharactersBridge(model: model)
        PromptBuilderBridge.ensure(model: model)
        MoviesBridge.current = MoviesBridge(model: model)
        Objects3DBridge.current = Objects3DBridge(model: model)
        NodeLibraryBridge.current = NodeLibraryBridge(model: model)
        EditorBridge.current = EditorBridge(model: model)
        InspectorBridge.current = InspectorBridge(model: model)
        Viewer3DBridge.ensure(model: model)
        ResultsBridge.current = ResultsBridge(model: model)
        SheetsBridge.current = SheetsBridge(model: model)
        WelcomeBridge.current = WelcomeBridge(model: model)
        LibraryAddBridge.current = LibraryAddBridge(model: model)
        // Last: it makes the chats' bridges (`ChatBridge`, `ChatSheetsBridge`) and registers the panels of the modules
        // above MGSurfaces with the main window's store.
        MainWindowBridge.ensure(model: model, modelStore: store)
    }
}
