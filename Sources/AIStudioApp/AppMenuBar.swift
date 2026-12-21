import AIStudioLibrary
import AppKit
import ChatKit
import MetalGraphicsLib
import NodesStandard
import UniformTypeIdentifiers

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// AIStudio's menu bar: AppKit's, on the library's menus (`AppMenuBar`, docs/AppShell.md in MetalGraphics). Every
/// item calls what the app's own controls call, and reads its title, enabled state and check mark from the model when
/// its menu is validated (when it opens, when its key is pressed, when automation lists it), so nothing here observes
/// anything. `Tests/Fixtures/menubar.json` holds what it shows in three states (`python3 Tools/menubar.py --check`),
/// and `Tools/coverage.json` maps each item to its command.
@MainActor
package enum AIStudioMenuBar {
    /// Fills the standard menu bar `run` built: File, Edit and View get the app's items, Generate and Graph are its
    /// own menus, Window gets the scenes, the Studio agent and the open items (⌘1–⌘9), Help the app's help.
    static func install(in bar: AppMenuBar, model: AppModel) {
        file(bar, model)
        edit(bar, model)
        view(bar, model)
        generate(bar.addMenu("Generate"), model)
        graph(bar.addMenu("Graph"), model)
        window(bar, model)
        bar.help.addItem(withTitle: "AIStudio Help", action: #selector(NSApplication.showHelp(_:)), keyEquivalent: "?")
    }

    private static let upArrow = String(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!)

    // MARK: File

    private static func file(_ bar: AppMenuBar, _ model: AppModel) {
        let file = bar.file
        // ⌘W is Close Workflow (or the key window, as below): the library's Close Window goes.
        if let close = bar.index(of: .closeWindow) { file.removeItem(at: close) }
        while file.numberOfItems > 0, file.item(at: file.numberOfItems - 1)?.isSeparatorItem == true {
            file.removeItem(at: file.numberOfItems - 1)
        }
        file.addCommand("New Workflow from Preset…", key: "n") { model.showPresetGallery = true }
        file.addCommand("New Blank Workflow", key: "t") { model.newTab() }
        file.addCommand("New Chat", key: "n", modifiers: [.command, .option]) { model.chatsModel.newChat() }
        file.addCommand("New Character Chat…", key: "n", modifiers: [.command, .control, .option]) {
            model.showCharacterGallery = true
        }
        file.addCommand("New Coding Chat…", key: "n", modifiers: [.command, .option, .shift]) {
            model.chatsModel.chooseProjectAndChat()
        }
        file.addCommand("New Prompt Chat", key: "p", modifiers: [.command, .control, .option]) { model.newPromptChat() }
        file.addCommand("New Movie", key: "n", modifiers: [.command, .control]) { model.moviesModel.newMovie() }
        file.addCommand("New 3D Object") { model.objects3D.newObject3D() }
        file.addCommand("Open…", key: "o") { openPanel(model: model) }
        file.addItem(.separator())
        file.addCommand("Close Workflow", key: "w", title: { closeTitle(model) }) { close(model) }
        file.addItem(.separator())
        file.addCommand("Save", key: "s") { TabCommands.save(model.active, model: model) }
        file.addCommand("Save As…", key: "s", modifiers: [.command, .shift]) { TabCommands.saveAs(model.active, model: model) }
        file.addCommand("Save as Preset…") { model.showSavePresetSheet = true }
    }

    private static func closeTitle(_ model: AppModel) -> String {
        model.welcomeInFront ? "Close" : model.activeMovie != nil ? "Close Movie" : model.activeObject != nil
            ? "Close 3D Object" : model.activeChat == nil ? "Close Workflow" : "Close Chat"
    }

    /// ⌘W: what is in front of the main window, or another window when it has the keys.
    private static func close(_ model: AppModel) {
        // With another window in front (Models, Settings), ⌘W closes that window: the main window's question would open
        // behind it.
        if let key = NSApp.keyWindow, key.identifier?.rawValue != AIStudioShell.mainSceneID,
           key.styleMask.contains(.closable) {
            key.performClose(nil)
        } else if model.welcomeInFront {
            // Nothing to close: the workflow behind the page isn't in sight.
        } else if let movie = model.activeMovie {
            model.moviesModel.closeMovie(movie.id)
        } else if let object = model.activeObject {
            model.objects3D.closeObject3D(object.id)
        } else if let chat = model.activeChat {
            model.chatsModel.closeChat(chat.id)
        } else {
            TabCommands.close(model.active, model: model)
        }
    }

    // MARK: Edit

    private static func edit(_ bar: AppMenuBar, _ model: AppModel) {
        let edit = bar.edit
        // Each tab has its own undo history; a chat or the welcome page in front: its text field's own undo.
        let textUndo: @MainActor @Sendable () -> Bool = { model.activeChat != nil || model.welcomeInFront }
        if let undo = bar.index(of: .undo) {
            edit.removeItem(at: undo)
            edit.insertCommand(
                "Undo", key: "z",
                enabled: { textUndo() || model.activeUndoManager.canUndo },
                title: { textUndo() || !model.activeUndoManager.canUndo ? "Undo" : "Undo \(model.activeUndoManager.undoActionName)" },
                at: undo
            ) {
                if textUndo() { NSApp.sendAction(NSSelectorFromString("undo:"), to: nil, from: nil) } else { model.activeUndoManager.undo() }
            }
        }
        if let redo = bar.index(of: .redo) {
            edit.removeItem(at: redo)
            edit.insertCommand(
                "Redo", key: "z", modifiers: [.command, .shift],
                enabled: { textUndo() || model.activeUndoManager.canRedo },
                title: { textUndo() || !model.activeUndoManager.canRedo ? "Redo" : "Redo \(model.activeUndoManager.redoActionName)" },
                at: redo
            ) {
                if textUndo() { NSApp.sendAction(NSSelectorFromString("redo:"), to: nil, from: nil) } else { model.activeUndoManager.redo() }
            }
        }
        // Delete, as AppKit's text has it (a tree's field loses its selection; the canvas's selection is deleted).
        if let paste = bar.index(of: .paste) {
            edit.insertItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""), at: paste + 1)
        }
        edit.addItem(.separator())
        // A file's selected lines (with their path and numbers) or a passage of the chat, into the quote bar.
        edit.addCommand("Reply with Selection", key: "l", enabled: { model.activeChat != nil }) { model.replyWithSelection() }
        edit.addItem(.separator())
    }

    // MARK: View

    private static func view(_ bar: AppMenuBar, _ model: AppModel) {
        let view = bar.view
        var at = bar.index(of: .enterFullScreen) ?? view.numberOfItems
        func add(
            _ title: String, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
            enabled: (@MainActor @Sendable () -> Bool)? = nil, checked: (@MainActor @Sendable () -> Bool)? = nil,
            title live: (@MainActor @Sendable () -> String)? = nil, action: @escaping @MainActor @Sendable () -> Void
        ) {
            view.insertCommand(title, key: key, modifiers: modifiers, enabled: enabled, checked: checked, title: live,
                               at: at, action: action)
            at += 1
        }
        func separator() {
            view.insertItem(.separator(), at: at)
            at += 1
        }
        func submenu(_ title: String, _ items: [(String, String)], key: String, fallback: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            for (title, value) in items {
                menu.addCommand(title, checked: { (AppDefaults.shared.string(forKey: key) ?? fallback) == value }) {
                    AppDefaults.shared.set(value, forKey: key)
                }
            }
            item.submenu = menu
            view.insertItem(item, at: at)
            at += 1
        }
        let d = AppDefaults.shared
        func flag(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        let chat: @MainActor @Sendable () -> ChatDocument? = { model.activeChat }
        let coding: @MainActor @Sendable () -> Bool = { model.activeChat?.isCoding == true }

        add("Show Sidebar", key: "s", [.command, .control],
            title: { flag("sidebarOpen", true) ? "Hide Sidebar" : "Show Sidebar" }) {
            d.set(!flag("sidebarOpen", true), forKey: "sidebarOpen")
        }
        add("Show Results Pane", key: "r", [.command, .option],
            title: { model.showResultsPane ? "Hide Results Pane" : "Show Results Pane" }) { model.showResultsPane.toggle() }
        add("Show Graph Helper", key: "h", [.command, .shift],
            title: { model.showHelper ? "Hide Graph Helper" : "Show Graph Helper" }) { model.showHelper.toggle() }
        add("Open Result in Viewer", key: "y", enabled: { model.displayedResult != nil }) { model.openViewer() }
        add("Show Side Panel", key: "s", [.command, .option], enabled: coding,
            title: { chat().map(model.chatsModel.sidePanelShown) == true ? "Hide Side Panel" : "Show Side Panel" }) {
            if let chat = chat() { model.chatsModel.toggleSidePanel(chat) }
        }
        for (pane, name, key) in [(SidePanel.files, "Files", "e"), (.plans, "Plans", "p"), (.web, "Browser", "b")] {
            if pane == .plans {
                add("Show Changes", key: "d", [.command, .shift], enabled: coding,
                    title: { chat()?.changesOpen == true ? "Hide Changes" : "Show Changes" }) {
                    if let chat = chat() { model.chatsModel.toggleChanges(chat) }
                }
            }
            add("Show \(name)", key: key, [.command, .shift], enabled: coding,
                title: { chat()?.sidePanel == pane ? "Hide \(name)" : "Show \(name)" }) {
                if let chat = chat() { model.chatsModel.toggleSidePanel(chat, pane) }
            }
        }
        add("Terminal", key: "`", .control, enabled: coding) {
            if let chat = chat() { model.chatsModel.toggleTerminal(chat) }
        }
        // (The chat view has the same shortcut, so it also works in the Studio agent's panel.)
        add("Show Every Step", key: "o", .control, enabled: { chat()?.isAgent == true },
            checked: { chat()?.transcript.showAllSteps == true }) {
            guard let chat = chat() else { return }
            chat.transcript.showAllSteps = chat.transcript.showAllSteps == true ? nil : true
        }
        separator()
        submenu("Appearance", AppAppearance.allCases.map { ($0.title, $0.rawValue) }, key: AppAppearance.defaultsKey,
                fallback: AppAppearance.system.rawValue)
        submenu("Wire Style", WireStyle.allCases.map { ($0.title, $0.rawValue) }, key: "wireStyle",
                fallback: WireStyle.rightAngle.rawValue)
        add("Show Model Wires", key: "m", [.command, .option], checked: { flag("showModelWires", false) }) {
            d.set(!flag("showModelWires", false), forKey: "showModelWires")
        }
        add("Show Minimap", checked: { flag("showMinimap", true) }) { d.set(!flag("showMinimap", true), forKey: "showMinimap") }
        separator()
        add("Switch to Last Used", key: "\t", .control) { model.switchToPrevious() }
        add("Show Next Open Item", key: "]", [.command, .shift]) { model.selectOpenItem(offset: 1) }
        add("Show Previous Open Item", key: "[", [.command, .shift]) { model.selectOpenItem(offset: -1) }
        separator()
    }

    // MARK: Generate

    private static func generate(_ menu: NSMenu, _ model: AppModel) {
        menu.addCommand("Queue Workflow", key: "\r") { model.enqueue(undoManager: model.activeUndoManager) }
        // With a chat in front that's replying, ⌘. stops the reply (like esc in its field); else the workflow run.
        let reply: @MainActor @Sendable () -> ChatDocument? = { model.activeChat.flatMap { $0.isStreaming ? $0 : nil } }
        menu.addCommand("Cancel Current", key: ".", enabled: { reply() != nil || model.isRunning },
                        title: { reply() != nil ? "Stop Reply" : "Cancel Current" }) {
            if let reply = reply() { model.chatsModel.stopReply(reply) } else { model.cancelCurrent() }
        }
        menu.addCommand("Cancel All", key: ".", modifiers: [.command, .shift]) { model.cancelAll() }
        menu.addItem(.separator())
        menu.addCommand("Models…", key: "m", modifiers: [.command, .shift]) { Windows.open(id: AIStudioShell.modelsSceneID) }
        menu.addCommand("Prompt Builder…", key: "p", modifiers: [.command, .option]) {
            Windows.open(id: AIStudioShell.promptBuilderSceneID)
        }
        menu.addCommand("Load Model Now") { model.preloadModel() }
        menu.addCommand("Unload Models") { model.unloadModels() }
    }

    // MARK: Graph

    private static func graph(_ menu: NSMenu, _ model: AppModel) {
        let undo: @MainActor @Sendable () -> UndoManager = { model.activeUndoManager }
        let selected: @MainActor @Sendable () -> Bool = { !model.selection.isEmpty }
        menu.addCommand("Add Node…", key: "k") {
            model.pendingWire = nil
            model.paletteLocation = nil
            model.showPalette = true
        }
        menu.addDynamicSubmenu("Add to Workflow") { MenuEntry.menuItems(model.addToWorkflowItems()) }
        menu.addItem(.separator())
        menu.addCommand("Arrange Graph", key: "l", modifiers: [.command, .shift],
                        title: { model.selection.count > 1 ? "Arrange Selection" : "Arrange Graph" }) {
            model.arrange(selectionOnly: model.selection.count > 1, undoManager: undo())
        }
        menu.addDynamicSubmenu("Align") {
            MenuEntry.menuItems(MenuEntry.alignItems(count: model.selection.count) { model.alignSelection($0, undoManager: undo()) })
        }
        menu.addCommand("Collapse Node", key: "c", modifiers: .option, enabled: selected,
                        title: { model.selectionAllCollapsed ? "Expand Node" : "Collapse Node" }) {
            model.toggleCollapsed(model.selection, undoManager: undo())
        }
        let d = AppDefaults.shared
        menu.addCommand("Snap to Grid", checked: { d.object(forKey: "snapToGrid") as? Bool ?? true }) {
            d.set(!(d.object(forKey: "snapToGrid") as? Bool ?? true), forKey: "snapToGrid")
        }
        menu.addItem(.separator())
        menu.addCommand("Copy Nodes", enabled: selected) { model.copySelection() }
        menu.addCommand("Cut Nodes", enabled: selected) { model.cutSelection(undoManager: undo()) }
        menu.addCommand("Paste Nodes") { model.paste(undoManager: undo()) }
        menu.addCommand("Paste Nodes with Connections", key: "v", modifiers: [.command, .shift]) {
            model.paste(keepExternalLinks: true, undoManager: undo())
        }
        menu.addCommand("Duplicate", key: "d", enabled: selected) { model.duplicateSelection(undoManager: undo()) }
        menu.addCommand("Group Selection", key: "g", enabled: selected) { model.groupSelection(undoManager: undo()) }
        menu.addCommand("Collapse to Subgraph", key: "g", modifiers: [.command, .option], enabled: selected) {
            model.collapseSelection(undoManager: undo())
        }
        menu.addCommand("Expand Subgraph", key: "g", modifiers: [.command, .shift], enabled: {
            model.selection.count == 1 && model.editorGraph[model.selection.first!]?.type == "Subgraph"
        }) {
            if let id = model.selection.first { model.expandSubgraph(id, undoManager: undo()) }
        }
        menu.addCommand("Exit Subgraph", key: upArrow, enabled: { !model.editingPath.isEmpty }) { model.exitSubgraph() }
    }

    // MARK: Window

    /// The scenes, the Studio agent and the welcome page, then the open workflows and recent chats (⌘1–⌘9, as the
    /// sidebar has no tabs), before Bring All to Front.
    private static func window(_ bar: AppMenuBar, _ model: AppModel) {
        let window = bar.window
        var at = bar.index(of: .bringAllToFront) ?? window.numberOfItems
        func add(_ title: String, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                 checked: (@MainActor @Sendable () -> Bool)? = nil, action: @escaping @MainActor @Sendable () -> Void) {
            window.insertCommand(title, key: key, modifiers: modifiers, checked: checked, at: at, action: action)
            at += 1
        }
        func separator() {
            window.insertItem(.separator(), at: at)
            at += 1
        }
        add("AIStudio") { Windows.open(id: AIStudioShell.mainSceneID) }
        add("Models") { Windows.open(id: AIStudioShell.modelsSceneID) }
        add("Prompt Builder") { Windows.open(id: AIStudioShell.promptBuilderSceneID) }
        separator()
        add("Studio Agent", key: "a", [.command, .option]) { model.studio.toggle() }
        add("Welcome", key: "0", checked: { model.welcomeInFront }) { model.showWelcome() }
        separator()
        window.insertDynamicSection(at: at) {
            let items = model.windowMenuItems.prefix(9)
            var entries = items.enumerated().map { i, item in
                AppMenuItem(model.title(of: item), key: String(i + 1), checked: item == model.frontItem) { model.show(item) }
            }
            if !entries.isEmpty { entries.append(.separator) }
            return entries
        }
    }

    // MARK: Open

    static let openableTypes: [UTType] = [.json, .png, .mpeg4Movie, .quickTimeMovie, .wav, .mpeg4Audio]

    /// File › Open: the workflow library in the app's picker (Finder for anywhere else).
    package static func openPanel(model: AppModel) {
        let message = "Open a workflow, or a PNG, video or sound made by AIStudio to restore its graph."
        model.chooseFile(
            title: "Open", message: message,
            roots: [FilePickerRoot(title: "Workflows", url: model.library.workflows),
                    FilePickerRoot(title: "Output", url: URL(fileURLWithPath: model.outputDirectory))],
            mode: .open(types: openableTypes, multiple: true),
            finder: {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = openableTypes
                panel.allowsMultipleSelection = true
                panel.directoryURL = model.library.workflows
                panel.message = message
                return panel.runModal() == .OK ? panel.urls : nil
            },
            onChoose: { urls in for url in urls { model.open(url) } })
    }
}
