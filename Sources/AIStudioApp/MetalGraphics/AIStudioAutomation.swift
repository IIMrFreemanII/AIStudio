import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGChat
import MGSurfaces
import NodesRemote

/// The app's MetalGraphics automation commands (docs/Automation.md): what the MetalGraphics surfaces do, on the same
/// path as their buttons, and the state `relaunch` keeps. The SwiftUI surfaces are still driven by `UIControl` and the
/// `--smoke-…` runs; each surface gets its commands here when it moves to MetalGraphics.
@MainActor
package enum AIStudioAutomation {
    /// Starts the live automation bridge when MetalGraphics' MCP server launched the app (`launch` with mode `live`).
    package static func enableIfRequested() {
        AutomationHost.enableLiveIfRequested(commands: commands)
    }

    package static var commands: [String: AutomationHost.Command] {
        [
            "aistudio.inspect": { _ in try inspect() },
            "tabs.new": { _ in
                let model = try ready()
                let tab = model.newTab()
                return try inspect(adding: ["added": .string(tab.id.uuidString)])
            },
            "tabs.select": { a in
                let model = try ready()
                guard let text = a["id"].string, let id = UUID(uuidString: text) else {
                    throw AutomationError("invalid_argument", "tabs.select needs an id from aistudio.inspect.")
                }
                guard model.tabs.contains(where: { $0.id == id }) else {
                    throw AutomationError("not_found", "No open tab with id \(text).")
                }
                model.activeTabID = id
                return try inspect()
            },
            "settings.open": { a in
                _ = try ready()
                if let text = a["tab"].string {
                    guard let tab = SettingsTab(rawValue: text) else { throw AutomationError("invalid_argument", "tab is general or agent.") }
                    // The tab the window shows, as a click on its tab bar chooses it (or the one it opens on).
                    SettingsWindowStore.shared.select(tab)
                }
                // The app menu's Settings… item (⌘,), as the user opens it: SwiftUI's Settings window opens no other way.
                guard let menu = NSApp.mainMenu?.items.first?.submenu,
                      let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command })
                else { throw AutomationError("not_found", "The app menu has no Settings… item.") }
                NSApp.activate(ignoringOtherApps: true)
                menu.performActionForItem(at: index)
                return try settingsInspect()
            },
            "settings.inspect": { _ in try settingsInspect() },
            "settings.set": { a in
                _ = try settingsBridge()
                guard let key = a["key"].string else { throw AutomationError("invalid_argument", "settings.set needs key and value.") }
                let m = SettingsStore.shared.model
                let value = a["value"]
                func text(_ allowed: [String]? = nil) throws -> String {
                    guard let v = value.string, allowed?.contains(v) ?? true else {
                        throw AutomationError("invalid_argument", "\(key) takes \(allowed.map { $0.joined(separator: ", ") } ?? "a string").")
                    }
                    return v
                }
                func flag() throws -> Bool {
                    guard let v = value.bool else { throw AutomationError("invalid_argument", "\(key) takes true or false.") }
                    return v
                }
                // Written to the model as the General tab's control writes it; the bridge applies it.
                switch key {
                case "appearance": m.appearance = try text(["system", "light", "dark"])
                case "wireStyle": m.wireStyle = try text(["rightAngle", "curved", "straight"])
                case "showModelWires": m.showModelWires = try flag()
                case "snapToGrid": m.snapToGrid = try flag()
                case "showMinimap": m.showMinimap = try flag()
                case "memoryBudget":
                    guard let v = value.number, (0.5 ... 0.95).contains(v) else {
                        throw AutomationError("invalid_argument", "memoryBudget takes 0.5 to 0.95.")
                    }
                    m.memoryBudget = v
                case "enhancePrompt": m.enhancePrompt = try text()
                case "editPrompt": m.editPrompt = try text()
                case "describePrompt": m.describePrompt = try text()
                default:
                    throw AutomationError("invalid_argument", "settings.set takes appearance, wireStyle, showModelWires, snapToGrid, showMinimap, memoryBudget, enhancePrompt, editPrompt or describePrompt.")
                }
                return try settingsInspect()
            },
            "settings.chooseFolder": { a in
                let bridge = try settingsBridge()
                guard let folder = a["folder"].string, let path = a["path"].string, !path.isEmpty else {
                    throw AutomationError("invalid_argument", "settings.chooseFolder needs folder (library, model or output) and path.")
                }
                // What the folder panel does with the folder picked.
                switch folder {
                case "library": bridge.setLibrary(path)
                case "model": bridge.setModelFolder(path)
                case "output": bridge.setOutputFolder(path)
                default: throw AutomationError("invalid_argument", "folder is library, model or output.")
                }
                return try settingsInspect()
            },
            "settings.addStyle": { _ in
                let bridge = try settingsBridge()
                let name = bridge.addStyle()
                return try settingsInspect(adding: ["added": name.map(AutomationValue.string) ?? .null])
            },
            "settings.editStyle": { a in
                _ = try settingsBridge()
                guard let index = a["index"].number.map({ Int($0) }), let item = SettingsStore.shared.item(at: index) else {
                    throw AutomationError("not_found", "No style at that index (settings.inspect lists them).")
                }
                // As the row's fields write it.
                if let name = a["name"].string { item.name = name }
                if let template = a["template"].string { item.template = template }
                return try settingsInspect()
            },
            "settings.removeStyle": { a in
                let bridge = try settingsBridge()
                guard let index = a["index"].number.map({ Int($0) }), SettingsStore.shared.item(at: index) != nil else {
                    throw AutomationError("not_found", "No style at that index (settings.inspect lists them).")
                }
                // As the row's Remove asks for it.
                bridge.removeStyle(at: index)
                return try settingsInspect()
            },
            "settings.restoreStyles": { _ in
                try settingsBridge().perform(.restoreStyles)
                return try settingsInspect()
            },
            "models.open": { _ in
                _ = try modelsBridge()
                // Generate ▸ Models… (⇧⌘M), as the user opens it.
                guard let (menu, index) = menuItem(titled: "Models…") else {
                    throw AutomationError("not_found", "The menu bar has no Models… item.")
                }
                NSApp.activate(ignoringOtherApps: true)
                menu.performActionForItem(at: index)
                return try modelsInspect()
            },
            "models.load": { _ in
                let model = try ready()
                // Generate ▸ Load Model Now: the workflow's image model read into memory (gigabytes): only when the user
                // asks. It refuses with no model chosen, one not on disk, or one loading already.
                try did(!model.modelLoading, "A model is loading already.")
                model.preloadModel()
                try did(model.modelLoading, model.lastError ?? "The model did not start loading.")
                return memoryInspect(model)
            },
            "models.unload": { _ in
                let model = try ready()
                // Generate ▸ Unload Models: every loaded image model freed (the memory menu frees them one at a time).
                await model.unloadModels().value
                return memoryInspect(model)
            },
            "models.inspect": { _ in try modelsInspect() },
            "models.download": { a in
                let bridge = try modelsBridge()
                let id = try catalogID(a)
                // Download… or Resume…: the sheet, which fetches the file list first.
                try did(bridge.perform(.download(id)), "\(id) is installed, not supported or unknown.")
                return try modelsInspect()
            },
            "models.startDownload": { a in
                let bridge = try modelsBridge()
                // The sheet's license toggle, then its Download button.
                if let accept = a["accept"].bool { ModelsStore.shared.model.downloadAccepted = accept }
                try did(bridge.perform(.startDownload),
                        "The download sheet is not open with its file list, its license accepted and room on disk.")
                return try modelsInspect()
            },
            "models.stop": { a in
                let bridge = try modelsBridge()
                let id = try catalogID(a)
                try did(bridge.perform(.stop(id)), "\(id) is not downloading.")
                return try modelsInspect()
            },
            "models.use": { a in
                let bridge = try modelsBridge()
                let id = try catalogID(a)
                try did(bridge.perform(.use(id)), "\(id) is not an installed image model.")
                return try modelsInspect()
            },
            "models.trash": { a in
                let bridge = try modelsBridge()
                let id = try catalogID(a)
                // Delete…: the confirmation dialog; its Move to Trash button moves it.
                try did(bridge.perform(.trash(id)), "\(id) is not installed.")
                return try modelsInspect()
            },
            "models.addFolder": { a in
                let bridge = try modelsBridge()
                let url = try existingPath(a)
                // What Add Model Folder… does with the folder picked.
                bridge.addFolder(url)
                return try modelsInspect()
            },
            "models.removeFolder": { a in
                let bridge = try modelsBridge()
                try did(bridge.perform(.removeFolder(try folderPath(a))), "No folder added by hand at that path.")
                return try modelsInspect()
            },
            "models.useFolder": { a in
                let bridge = try modelsBridge()
                try did(bridge.perform(.useFolder(try folderPath(a))),
                        "No folder at that path that holds a model the app runs.")
                return try modelsInspect()
            },
            "models.addFromLink": { a in
                let bridge = try modelsBridge()
                guard let kind = a["kind"].string, ["lora", "model"].contains(kind) else {
                    throw AutomationError("invalid_argument", "models.addFromLink takes kind lora or model.")
                }
                bridge.perform(.addFromLink(kind))
                return try modelsInspect()
            },
            "models.addFile": { a in
                let bridge = try modelsBridge()
                let url = try existingPath(a)
                // What Add LoRA File… does with the file picked: the Add sheet for it.
                bridge.addFile(url)
                return try modelsInspect()
            },
            "models.library": { a in
                let bridge = try modelsBridge()
                guard let id = a["id"].string, let action = a["action"].string else {
                    throw AutomationError("invalid_argument", "models.library needs id and action (models.inspect lists each item's menu).")
                }
                try did(bridge.libraryAction(id, action), "No item \(id), or its menu has no \(action) now.")
                return try modelsInspect()
            },
            "models.rename": { a in
                let bridge = try modelsBridge()
                guard let id = a["id"].string, let title = a["title"].string else {
                    throw AutomationError("invalid_argument", "models.rename needs id and title.")
                }
                // Rename… in the item's menu, the sheet's field, then its Rename button.
                try did(bridge.libraryAction(id, "rename"), "No library item \(id).")
                ModelsStore.shared.model.renameDraft = title
                try did(bridge.perform(.rename), "The title is empty.")
                return try modelsInspect()
            },
            "models.dismiss": { _ in
                try modelsBridge().dismissAll()
                return try modelsInspect()
            },
            "servers.open": { _ in
                let model = try ready()
                _ = try serversBridge()
                // What Manage Servers… and the Add a GPU Server buttons do: the rail opens on the panel.
                model.showServersPanel = true
                return try serversInspect()
            },
            "servers.inspect": { _ in try serversInspect() },
            "servers.show": { a in
                let bridge = try serversBridge()
                guard let tab = a["tab"].string.flatMap(ServersTab.init(rawValue:)) else {
                    throw AutomationError("invalid_argument", "servers.show takes tab servers or languageModels.")
                }
                let hasGPU = !(try ready()).connections.gpuServers.isEmpty
                try did(tab == .servers || hasGPU,
                        "Language Models shows only while a GPU server is saved.")
                bridge.tab = tab
                return try serversInspect()
            },
            "servers.refresh": { _ in
                try did(try serversBridge().perform(.refreshAll), "The servers are being checked already.")
                return try serversInspect()
            },
            "servers.target": { a in
                let bridge = try serversBridge()
                let id = try serverID(a, local: true)
                try did(bridge.perform(.target(id)), "\(id) is a GPU server: its nodes pick it.")
                return try serversInspect()
            },
            "servers.check": { a in
                let bridge = try serversBridge()
                let id = try serverID(a)
                try did(bridge.perform(.check(id)), "\(id) is being checked already.")
                return try serversInspect()
            },
            "servers.dashboard": { a in
                let bridge = try serversBridge()
                let id = try serverID(a)
                guard let url = bridge.dashboardURL(id) else {
                    throw AutomationError("invalid_state", "\(id) is a GPU server or has no valid URL.")
                }
                // An automated run opens nothing: it reports where it would go.
                try did(bridge.perform(.dashboard(id)), "\(id) has no dashboard.")
                return try serversInspect(adding: ["dashboard": .string(url.absoluteString)])
            },
            "servers.functions": { a in
                let bridge = try serversBridge()
                let id = try serverID(a)
                try did(bridge.showFunctions(id, a["open"].bool ?? true), "\(id) is not a GPU server that answered.")
                return try serversInspect()
            },
            "servers.add": { a in
                let bridge = try serversBridge()
                if let kind = a["kind"].string {
                    guard let k = ServerConnection.Kind(rawValue: kind) else {
                        throw AutomationError("invalid_argument", "servers.add takes kind aistudio or gpu.")
                    }
                    bridge.add(kind: k)
                } else {
                    bridge.perform(.add)
                }
                return try serversInspect()
            },
            "servers.edit": { a in
                let bridge = try serversBridge()
                try did(bridge.perform(.edit(try serverID(a))), "No such server.")
                return try serversInspect()
            },
            "servers.editor": { a in
                let bridge = try serversBridge()
                // The editor's fields, as typed. Never the token: automation types none.
                let kind = try a["kind"].string.map { k in
                    guard let kind = ServerConnection.Kind(rawValue: k) else {
                        throw AutomationError("invalid_argument", "kind is aistudio or gpu.")
                    }
                    return kind
                }
                try did(bridge.setEditor(kind: kind, name: a["name"].string, url: a["url"].string),
                        "The editor is not open, or its kind can't change (a saved server).")
                return try serversInspect()
            },
            "servers.test": { _ in
                try did(try serversBridge().perform(.test), "The editor is not open with a valid URL, or a test is running.")
                return try serversInspect()
            },
            "servers.save": { _ in
                try did(try serversBridge().perform(.save),
                        "The editor is not open with a valid URL, or a new server has no token (type it in the field).")
                return try serversInspect()
            },
            "servers.remove": { a in
                let bridge = try serversBridge()
                try did(bridge.perform(.remove(try serverID(a))), "No such server.")
                return try serversInspect()
            },
            "servers.dismiss": { _ in
                try serversBridge().dismiss()
                return try serversInspect()
            },
            "queue.open": { _ in
                _ = try queueBridge()
                // The rail's Queue button: the sidebar opens on the panel.
                AppDefaults.shared.set(SidebarPanel.queue.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                return try queueInspect()
            },
            "queue.inspect": { _ in try queueInspect() },
            "queue.add": { _ in
                let model = try ready()
                _ = try queueBridge()
                // Generate ▸ Queue Workflow (⌘↩), the toolbar's Generate: the workflow in front, queued, which starts a
                // generation (real work on the model; a paid server's run asks in its cost sheet first). Only on a run
                // the user means; checks reach it only where it refuses.
                let ids = model.enqueue(undoManager: model.activeUndoManager)
                try did(!ids.isEmpty, model.lastError ?? "The workflow was not queued.")
                var r = try queueInspect()
                if case .object(var o) = r {
                    o["added"] = .array(ids.map { .string($0.uuidString) })
                    r = .object(o)
                }
                return r
            },
            "queue.clearFinished": { _ in
                try did(try queueBridge().perform(.clearFinished), "Nothing in the queue has finished.")
                return try queueInspect()
            },
            "queue.cancelAll": { _ in
                try did(try queueBridge().perform(.cancelAll), "Nothing in the queue is waiting.")
                return try queueInspect()
            },
            "queue.cancel": { a in
                let bridge = try queueBridge()
                let row = try queueRow(a)
                // The row's button while it runs: Cancel a job, Stop a plot with cells left.
                let stops = row.isPlot ? row.state != "done" : row.state == "running"
                try did(stops, "\(row.id) is not running (queue.remove removes it).")
                try did(bridge.perform(.rowButton(row.id)), "\(row.id) can't be cancelled now.")
                return try queueInspect()
            },
            "queue.remove": { a in
                let bridge = try queueBridge()
                let row = try queueRow(a)
                let removes = row.isPlot ? row.state == "done" : row.state != "running"
                try did(removes, "\(row.id) is running (queue.cancel stops it).")
                try did(bridge.perform(.rowButton(row.id)), "\(row.id) can't be removed now.")
                return try queueInspect()
            },
            "queue.move": { a in
                let bridge = try queueBridge()
                guard let from = a["from"].array?.compactMap({ $0.number.map(Int.init) }), !from.isEmpty,
                      let to = a["to"].number.map(Int.init) else {
                    throw AutomationError("invalid_argument", "queue.move needs from (row indices) and to (an offset).")
                }
                try did(bridge.perform(.move(IndexSet(from), to)),
                        "Rows can't move with an XY plot queued, or the indices are out of range.")
                return try queueInspect()
            },
            "nodes.open": { _ in
                _ = try nodesBridge()
                // The rail's Node Library icon, as the user opens the panel.
                AppDefaults.shared.set(SidebarPanel.nodes.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                return try nodesInspect()
            },
            "nodes.inspect": { _ in try nodesInspect() },
            "nodes.search": { a in
                let bridge = try nodesBridge()
                guard let query = a["query"].string else {
                    throw AutomationError("invalid_argument", "nodes.search needs a query (\"\" clears it).")
                }
                bridge.search(query)
                return try nodesInspect()
            },
            "nodes.add": { a in
                let bridge = try nodesBridge()
                guard let type = a["type"].string else { throw AutomationError("invalid_argument", "nodes.add needs a type.") }
                // A click on its row: the graph editor adds it at the centre of the view.
                try did(bridge.perform(.add(type)), "No node type \(type) (nodes.inspect lists them).")
                return try inspect()
            },
            "workflows.open": { _ in
                let bridge = try workflowsBridge()
                // The rail's Workflows icon, as the user opens the panel.
                AppDefaults.shared.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                bridge.appeared()
                return try workflowsInspect()
            },
            "workflows.inspect": { _ in try workflowsInspect() },
            "workflows.search": { a in
                let bridge = try workflowsBridge()
                guard let query = a["query"].string else {
                    throw AutomationError("invalid_argument", "workflows.search needs a query (\"\" clears it).")
                }
                bridge.search(query)
                return try workflowsInspect()
            },
            "workflows.refresh": { _ in
                try workflowsBridge().perform(.refresh)
                return try workflowsInspect()
            },
            "workflows.toggle": { a in
                try did(try workflowsBridge().perform(.toggleFolder(try workflowPath(a))), "That is not a folder of the library.")
                return try workflowsInspect()
            },
            "workflows.openFile": { a in
                try did(try workflowsBridge().perform(.open(try workflowPath(a))), "That workflow could not be opened.")
                return try inspect(adding: ["workflows": try workflowsInspect()])
            },
            "workflows.activate": { a in
                try did(try workflowsBridge().perform(.activate(try workflowTab(a))), "No open workflow with that id.")
                return try inspect(adding: ["workflows": try workflowsInspect()])
            },
            "workflows.close": { a in
                // A workflow with changes asks Save / Don't Save / Cancel first, in the window (SwiftUI's alert).
                try did(try workflowsBridge().perform(.close(try workflowTab(a))), "No open workflow with that id.")
                return try inspect(adding: ["workflows": try workflowsInspect()])
            },
            "workflows.closeOthers": { a in
                try did(try workflowsBridge().perform(.closeOthers(try workflowTab(a))), "No other workflow is open.")
                return try inspect(adding: ["workflows": try workflowsInspect()])
            },
            "workflows.save": { a in
                let bridge = try workflowsBridge()
                let id = try workflowTab(a)
                try did(try ready().tabs.first { $0.id.uuidString == id }?.fileURL != nil,
                        "It is not saved yet: its Save… asks for a name in the window's file picker (File ▸ Save As…).")
                bridge.perform(.save(id))
                return try workflowsInspect()
            },
            "workflows.duplicateTab": { a in
                try did(try workflowsBridge().perform(.duplicateTab(try workflowTab(a))), "No open workflow with that id.")
                return try inspect(adding: ["workflows": try workflowsInspect()])
            },
            "workflows.newFolder": { a in
                let bridge = try workflowsBridge()
                let parent = a["in"].string
                try did(bridge.perform(.newFolder(parent)), "That is not a folder of the library.")
                return try workflowsInspect()
            },
            "workflows.rename": { a in
                let bridge = try workflowsBridge()
                try did(bridge.perform(.rename(try workflowPath(a))), "That is not in the library.")
                if let name = a["name"].string {
                    WorkflowsStore.shared.model.renameDraft = name
                    try did(bridge.perform(.confirmRename), "It needs a name.")
                }
                return try workflowsInspect()
            },
            "workflows.duplicate": { a in
                try did(try workflowsBridge().perform(.duplicate(try workflowPath(a))), "Only a saved workflow duplicates.")
                return try workflowsInspect()
            },
            "workflows.move": { a in
                let bridge = try workflowsBridge()
                let path = try workflowPath(a)
                guard let to = a["to"].string else {
                    throw AutomationError("invalid_argument", "workflows.move needs to: a folder of the library, or its top.")
                }
                try did(bridge.perform(.move(path, to: (to as NSString).expandingTildeInPath)),
                        "It can't move there (not a folder of the library, itself, or where it is).")
                return try workflowsInspect()
            },
            "workflows.trash": { a in
                try did(try workflowsBridge().perform(.trash(try workflowPath(a))), "That is not in the library.")
                return try workflowsInspect()
            },
            "workflows.import": { a in
                let bridge = try workflowsBridge()
                guard let paths = a["paths"].array?.compactMap(\.string), !paths.isEmpty else {
                    throw AutomationError("invalid_argument", "workflows.import needs paths (workflow files to move into the library).")
                }
                let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                for url in urls where !FileManager.default.fileExists(atPath: url.path) {
                    throw AutomationError("not_found", "Nothing at \(url.path).")
                }
                // What a drop from Finder on the panel does: the files move into the library's top.
                try did(bridge.perform(.moveToTop(urls)), "They are in the library's top already.")
                return try workflowsInspect()
            },
            "workflows.dismiss": { _ in
                _ = try workflowsBridge()
                let m = WorkflowsStore.shared.model
                try did(m.renameShown, "The rename sheet is not up.")
                m.renameShown = false
                return try workflowsInspect()
            },
            "assets.open": { a in
                let bridge = try assetsBridge()
                if let tab = a["tab"].string {
                    guard ["input", "output"].contains(tab) else {
                        throw AutomationError("invalid_argument", "tab is input or output.")
                    }
                    bridge.set { $0.tab = tab }
                }
                // The rail's Assets icon, as the user opens the panel.
                AppDefaults.shared.set(SidebarPanel.assets.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                bridge.appeared()
                return try assetsInspect()
            },
            "assets.inspect": { _ in try assetsInspect() },
            "assets.set": { a in
                let bridge = try assetsBridge()
                if let tab = a["tab"].string, !["input", "output"].contains(tab) {
                    throw AutomationError("invalid_argument", "tab is input or output.")
                }
                let kinds = ["all"] + AssetKind.allCases.map(\.rawValue)
                if let filter = a["inputFilter"].string, !kinds.contains(filter) {
                    throw AutomationError("invalid_argument", "inputFilter is one of \(kinds.joined(separator: ", ")).")
                }
                if let workflow = a["workflow"].string, !workflow.isEmpty,
                   !AssetsStore.shared.workflowNames.contains(workflow) {
                    throw AutomationError("not_found", "No results from a workflow named \(workflow) (assets.inspect lists them).")
                }
                bridge.set { m in
                    if let v = a["tab"].string { m.tab = v }
                    if let v = a["inputQuery"].string { m.inputQuery = v }
                    if let v = a["inputFilter"].string { m.inputFilter = v }
                    if let v = a["outputQuery"].string { m.outputQuery = v }
                    if let v = a["favoritesOnly"].bool { m.favoritesOnly = v }
                    if let v = a["grid"].bool { m.gridLayout = v }
                    if let v = a["workflow"].string { m.workflow = v }
                }
                return try assetsInspect()
            },
            "assets.import": { a in
                let bridge = try assetsBridge()
                guard let paths = a["paths"].array?.compactMap(\.string), !paths.isEmpty else {
                    throw AutomationError("invalid_argument", "assets.import needs paths (files to copy into the input folder).")
                }
                let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                for url in urls where !FileManager.default.fileExists(atPath: url.path) {
                    throw AutomationError("not_found", "Nothing at \(url.path).")
                }
                // What a drop from Finder on the Input grid does.
                bridge.perform(.importURLs(urls))
                return try assetsInspect()
            },
            "assets.refresh": { _ in
                let bridge = try assetsBridge()
                bridge.perform(.refreshInput)
                bridge.perform(.refreshOutput)
                return try assetsInspect()
            },
            "assets.show": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                let viewer = a["viewer"].bool ?? false
                if input {
                    try did(bridge.perform(.showInput(id, viewer: viewer)), "\(id) could not be shown.")
                } else {
                    let compare = a["compare"].bool ?? false
                    try did(bridge.perform(.showOutput(id, viewer: viewer, compare: compare)),
                            "Nothing to compare with: show an image first, then compare another.")
                }
                return try assetsInspect()
            },
            "assets.addToWorkflow": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(input, "Only an input file adds to the workflow (assets.copyToInput copies a result there).")
                bridge.perform(.addToWorkflow(id))
                return try inspect(adding: ["assets": try assetsInspect()])
            },
            "assets.useAsReference": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(input && bridge.perform(.useAsReference(id)), "The workflow takes no reference image from that file now.")
                return try inspect(adding: ["assets": try assetsInspect()])
            },
            "assets.useAsFirstFrame": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(input && bridge.perform(.useAsFirstFrame(id)), "The workflow takes no first frame from that file now.")
                return try inspect(adding: ["assets": try assetsInspect()])
            },
            "assets.rename": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(input, "Only an input file renames here.")
                bridge.perform(.rename(id))
                if let name = a["name"].string {
                    AssetsStore.shared.model.renameDraft = name
                    try did(bridge.perform(.confirmRename), "A file needs a name.")
                }
                return try assetsInspect()
            },
            "assets.trash": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                bridge.perform(input ? .trashInput(id) : .trashOutput(id))
                return try assetsInspect()
            },
            "assets.restore": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(!input, "Only a result restores its graph.")
                bridge.perform(.restoreGraph(id))
                return try inspect()
            },
            "assets.copyToInput": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(!input, "It is in the input folder already.")
                bridge.perform(.copyToInput(id))
                return try assetsInspect()
            },
            "assets.favorite": { a in
                let bridge = try assetsBridge()
                let (id, input) = try assetID(a)
                try did(!input, "Only a result is a favorite.")
                bridge.perform(.toggleFavorite(id))
                return try assetsInspect()
            },
            "assets.dismiss": { _ in
                _ = try assetsBridge()
                let m = AssetsStore.shared.model
                try did(m.renameShown, "The rename sheet is not up.")
                m.renameShown = false
                return try assetsInspect()
            },
            "presets.open": { _ in
                _ = try presetsBridge()
                // The rail's Presets icon, as the user opens the panel.
                AppDefaults.shared.set(SidebarPanel.presets.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                return try presetsInspect()
            },
            "presets.inspect": { _ in try presetsInspect() },
            "presets.gallery": { _ in
                // File ▸ New Workflow from Preset… (⌘N) and the panel's Gallery… set the same flag.
                try presetsBridge().perform(.showGallery)
                return try presetsInspect()
            },
            "presets.search": { a in
                let bridge = try presetsBridge()
                guard let query = a["query"].string else {
                    throw AutomationError("invalid_argument", "presets.search needs a query (\"\" clears it).")
                }
                bridge.search(query)
                return try presetsInspect()
            },
            "presets.use": { a in
                let bridge = try presetsBridge()
                let item = try presetItem(a)
                try did(item.available, "\(item.name) can't run yet: presets.getModel gets what it lacks.")
                try did(bridge.perform(.open(item.id)), "\(item.name) could not open.")
                return try inspect(adding: ["presets": try presetsInspect()])
            },
            "presets.getModel": { a in
                let bridge = try presetsBridge()
                let item = try presetItem(a)
                try did(!item.available, "\(item.name) already runs here.")
                bridge.perform(.getModel(item.id))
                return try presetsInspect()
            },
            "presets.delete": { a in
                let bridge = try presetsBridge()
                let item = try presetItem(a)
                try did(!item.isBuiltIn, "\(item.name) is built in; only your own presets can be deleted.")
                bridge.perform(.delete(item.id))
                return try presetsInspect()
            },
            "presets.blank": { _ in
                try presetsBridge().perform(.blank)
                return try inspect()
            },
            "presets.saveSheet": { _ in
                // File ▸ Save as Preset…, the inspector's and the panel's buttons.
                try presetsBridge().perform(.showSave)
                return try presetsInspect()
            },
            "presets.save": { a in
                let bridge = try presetsBridge()
                let m = PresetsStore.shared.model
                try did(m.saveShown, "The Save as Preset sheet is not up (presets.saveSheet shows it).")
                if let name = a["name"].string { m.saveName = name }
                if let category = a["category"].string {
                    guard PresetCategoryStyle.order.contains(category) else {
                        throw AutomationError("invalid_argument", "category is one of \(PresetCategoryStyle.order.joined(separator: ", ")).")
                    }
                    m.saveCategory = category
                }
                if let summary = a["summary"].string { m.saveSummary = summary }
                try did(bridge.perform(.save), "A preset needs a name.")
                return try presetsInspect()
            },
            "presets.dismiss": { _ in
                let bridge = try presetsBridge()
                let m = PresetsStore.shared.model
                try did(m.galleryShown || m.saveShown, "Neither the gallery nor the Save as Preset sheet is up.")
                bridge.closeGallery()
                bridge.closeSave()
                return try presetsInspect()
            },
            "state.save": { _ in
                let model = try ready()
                let tabs: [AutomationValue] = try model.tabs.map { tab in
                    let graph = String(decoding: try JSONEncoder().encode(tab.graph), as: UTF8.self)
                    return ["name": .string(tab.name), "graph": .string(graph)]
                }
                let active = model.tabs.firstIndex { $0.id == model.activeTabID } ?? 0
                return ["tabs": .array(tabs), "active": .number(Double(active))]
            },
            "state.restore": { a in
                let model = try ready()
                guard let saved = a["tabs"].array, !saved.isEmpty else { return try inspect() }
                let old = model.tabs.map(\.id)
                var opened: [(tab: WorkflowDocument, name: String)] = []
                for item in saved {
                    guard let text = item["graph"].string else { continue }
                    let graph = try JSONDecoder().decode(Graph.self, from: Data(text.utf8))
                    let name = item["name"].string ?? "Untitled"
                    opened.append((model.openTab(graph, name: name), name))
                }
                for id in old { model.closeTab(id) }
                // Opened beside the old tabs, they got unique names ("Untitled 2"): the saved ones, now they're gone.
                for (tab, name) in opened { tab.name = name }
                let ids = opened.map(\.tab.id)
                let active = Int(a["active"].number ?? 0)
                if ids.indices.contains(active) { model.activeTabID = ids[active] }
                return try inspect()
            },
        ].merging(Self.editorCommands) { first, _ in first }
            .merging(Self.extraCommands) { first, _ in first }
            .merging(AIStudioGraph.commands) { first, _ in first }
    }

    /// Commands of the modules above the app (the Studio agent's `studio.*`), handed over by `main.swift`.
    package static var extraCommands: [String: AutomationHost.Command] = [:]

    /// The open tabs and the revision of what the MetalGraphics surfaces show (every tab change advances it).
    static func inspect(adding extra: [String: AutomationValue] = [:]) throws -> AutomationValue {
        let model = try ready()
        let tabs: [AutomationValue] = model.tabs.map { tab in
            ["id": .string(tab.id.uuidString), "name": .string(tab.name), "dirty": .bool(tab.isDirty),
             "active": .bool(tab.id == model.activeTabID)]
        }
        var result: [String: AutomationValue] = [
            "tabs": .array(tabs),
            "activeTab": .string(model.activeTabID.uuidString),
            "revision": .number(Double(TabsStore.shared.revision)),
            "metalGraphicsPreview": .bool(MetalGraphicsPreview.isEnabled),
        ]
        result.merge(extra) { _, new in new }
        return .object(result)
    }

    /// The General tab's model, as the bridge keeps it, and the styles.
    static func settingsInspect(adding extra: [String: AutomationValue] = [:]) throws -> AutomationValue {
        _ = try settingsBridge()
        let m = SettingsStore.shared.model
        var result: [String: AutomationValue] = [
            "tab": .string(SettingsWindowStore.shared.model.tab),
            "appearance": .string(m.appearance), "wireStyle": .string(m.wireStyle),
            "showModelWires": .bool(m.showModelWires), "snapToGrid": .bool(m.snapToGrid), "showMinimap": .bool(m.showMinimap),
            "memoryBudget": .number(m.memoryBudget), "memoryTotalGB": .number((m.memoryTotalGB * 10).rounded() / 10),
            "libraryPath": .string(m.libraryPath), "libraryNext": .string(m.libraryNext),
            "modelPath": .string(m.modelPath), "outputDirectory": .string(m.outputDirectory),
            "claude": ["installed": .bool(!m.claudePath.isEmpty), "version": .string(m.claudeVersion),
                       "outdated": .bool(m.claudeOutdated), "tokenSaved": .bool(m.claudeTokenSaved)],
            "server": ["state": .string(m.serverState), "status": .string(m.serverStatus),
                       "available": .bool(m.serverAvailable), "uv": .bool(!m.uvPath.isEmpty),
                       "llamaCommit": .string(m.llamaCommit)],
            "assistant": ["enhance": .bool(!m.enhancePrompt.isEmpty), "edit": .bool(!m.editPrompt.isEmpty),
                          "describe": .bool(!m.describePrompt.isEmpty)],
            "styles": .array(SettingsStore.shared.styles.map { ["name": .string($0.name), "template": .string($0.template)] }),
        ]
        result.merge(extra) { _, new in new }
        return .object(result)
    }

    /// The Models window's model and lists, as the bridge keeps them, and its sheets.
    static func modelsInspect() throws -> AutomationValue {
        let bridge = try modelsBridge()
        let store = ModelsStore.shared
        let m = store.model
        func library(_ list: ModelsList) -> AutomationValue {
            .array(store.libraryItems(list).map { item in
                ["id": .string(item.id), "title": .string(item.title), "family": .string(item.family),
                 "places": .string(item.places), "triggerWords": .string(item.triggerWords),
                 "menu": .array(item.menu.filter { $0.kind != .separator }.map { e in
                     ["title": .string(e.title), "action": .string(e.action), "enabled": .bool(e.enabled),
                      "checked": .bool(e.checked)]
                 })]
            })
        }
        let add: AutomationValue = bridge.addRequest.map { r in
            if case .file(let url) = r.source { return ["source": "file", "path": .string(url.path)] }
            return ["source": "link", "input": .string(r.input)]
        } ?? .null
        return [
            "modelsDirectory": .string(m.modelsDirectory),
            "catalog": .array(store.catalogItems.map { item in
                ["id": .string(item.id), "name": .string(item.name), "state": .string(item.state),
                 "progress": .number(item.progress), "supported": .bool(item.supported), "gated": .bool(item.gated),
                 "resumable": .bool(item.resumable), "failure": .string(item.failure)]
            }),
            "linkModels": library(.linkModels),
            "loras": library(.loras),
            "folders": .array(store.folderItems.map { f in
                ["path": .string(f.path), "name": .string(f.name), "detail": .string(f.detail), "usable": .bool(f.usable)]
            }),
            "tokens": ["huggingFace": .bool(m.hfTokenSaved), "civitai": .bool(m.civitaiSaved)],
            "download": ["shown": .bool(m.downloadShown), "id": .string(m.downloadID), "state": .string(m.downloadState),
                         "size": .string(m.downloadSize), "free": .string(m.downloadFree), "fits": .bool(m.downloadFits),
                         "licenses": .string(m.downloadLicenses), "accepted": .bool(m.downloadAccepted)],
            "trash": ["shown": .bool(m.trashShown), "id": .string(m.trashID)],
            "rename": ["shown": .bool(m.renameShown), "id": .string(m.renameID)],
            "add": add,
        ]
    }

    /// The Servers panel's rows and editor, as the bridge keeps them, and where the active tab runs.
    static func serversInspect(adding extra: [String: AutomationValue] = [:]) throws -> AutomationValue {
        let bridge = try serversBridge()
        let model = try ready()
        let store = ServersStore.shared
        let m = store.model
        func rows(_ list: ServersList) -> AutomationValue {
            .array(store.items(list).map { item in
                ["id": .string(item.id), "name": .string(item.name), "detail": .string(item.detail),
                 "status": .string(item.status), "target": .bool(item.isTarget), "info": .string(item.info),
                 "failure": .string(item.failure), "insecure": .bool(item.insecure),
                 "functions": .string(item.gpuSummary), "functionsOpen": .bool(item.tasksOpen)]
            })
        }
        var result: [String: AutomationValue] = [
            "tab": .string(bridge.tab.rawValue),
            "target": .string(model.active.backendID),
            "refreshing": .bool(m.refreshing),
            "mac": rows(.mac),
            "gpu": rows(.gpu),
            "editor": ["shown": .bool(m.editorShown), "id": .string(m.editorID), "new": .bool(m.editorIsNew),
                       "kind": .string(m.editorKind), "name": .string(m.editorName), "url": .string(m.editorURL),
                       "urlValid": .bool(m.editorURLValid), "insecure": .bool(m.editorInsecure),
                       "tokenTyped": .bool(!m.editorToken.isEmpty), "testing": .bool(m.editorTesting),
                       "result": .string(m.editorResult), "ok": .bool(m.editorOK)],
        ]
        result.merge(extra) { _, new in new }
        return .object(result)
    }

    private static func serversBridge() throws -> ServersBridge {
        guard let bridge = ServersBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// A saved server's id (`local`, This Mac, only where `local` allows it).
    private static func serverID(_ a: AutomationValue, local: Bool = false) throws -> String {
        let model = try ready()
        guard let id = a["id"].string,
              (local && id == BackendID.local) || model.connections.connection(id) != nil else {
            throw AutomationError("not_found", "No server with that id (servers.inspect lists them).")
        }
        return id
    }

    /// The image models in memory, as the toolbar's memory menu and the inspector's Loaded row show them.
    static func memoryInspect(_ model: AppModel) -> AutomationValue {
        [
            "status": .string(model.modelStatus), "loading": .bool(model.modelLoading), "modelPath": .string(model.modelPath),
            "loaded": .array(model.loadedModels.map { ["key": .string($0.key), "bytes": .number(Double($0.bytes)), "pinned": .bool($0.pinned)] }),
        ]
    }

    /// The Queue panel's rows, as the bridge keeps them, and its header.
    static func queueInspect() throws -> AutomationValue {
        _ = try queueBridge()
        let store = QueueStore.shared
        let m = store.model
        return [
            "empty": .bool(m.isEmpty), "hasFinished": .bool(m.hasFinished), "hasPending": .bool(m.hasPending),
            "rows": .array(store.allItems.map { item in
                ["id": .string(item.id), "plot": .bool(item.isPlot), "title": .string(item.title),
                 "subtitle": .string(item.subtitle), "state": .string(item.state), "detail": .string(item.detail),
                 "progress": .number(item.progress)]
            }),
        ]
    }

    /// The Node Library as its search leaves it: each node type with its name and category.
    static func nodesInspect() throws -> AutomationValue {
        _ = try nodesBridge()
        let store = NodeLibraryStore.shared
        return [
            "query": .string(store.model.query), "noMatches": .bool(store.model.noMatches),
            "nodes": .array(store.shown.map { ["type": .string($0.id), "name": .string($0.displayName), "category": .string($0.category)] }),
        ]
    }

    private static func nodesBridge() throws -> NodeLibraryBridge {
        guard let bridge = NodeLibraryBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// The Workflows panel's rows, as the bridge keeps them.
    static func workflowsInspect() throws -> AutomationValue {
        _ = try workflowsBridge()
        let store = WorkflowsStore.shared
        let m = store.model
        let items = store.allItems
        return [
            "query": .string(m.query), "libraryEmpty": .bool(m.libraryEmpty), "root": .string(store.libraryRoot),
            "open": .array(items.filter { $0.kind == "open" }.map { i in
                ["id": .string(String(i.id.dropFirst(5))), "name": .string(i.name), "front": .bool(i.selected),
                 "running": .bool(i.running), "dirty": .bool(i.dirty), "saved": .bool(i.saved)]
            }),
            "library": .array(items.filter { $0.kind == "folder" || $0.kind == "workflow" }.map { i in
                let folder = i.kind == "folder"
                var o: [String: AutomationValue] = [
                    "kind": .string(i.kind), "name": .string(i.name), "depth": .number(Double(i.depth)),
                    "path": .string(String(i.id.dropFirst(folder ? 7 : 3))),
                ]
                if folder { o["expanded"] = .bool(i.expanded) } else { o["open"] = .bool(i.isOpen); o["front"] = .bool(i.selected) }
                return .object(o)
            }),
            "rename": m.renameShown ? ["title": .string(m.renameTitle), "name": .string(m.renameDraft)] : .null,
        ]
    }

    private static func workflowsBridge() throws -> WorkflowsBridge {
        guard let bridge = WorkflowsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func workflowPath(_ a: AutomationValue) throws -> String {
        guard let path = a["path"].string, !path.isEmpty else {
            throw AutomationError("invalid_argument", "It needs a path (workflows.inspect lists them).")
        }
        let p = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: p) else { throw AutomationError("not_found", "Nothing at \(p).") }
        return p
    }

    /// An open workflow's id. Looked up in the app, not the panel's mirror, which follows a turn later.
    private static func workflowTab(_ a: AutomationValue) throws -> String {
        let model = try ready()
        guard let id = a["id"].string, model.tabs.contains(where: { $0.id.uuidString == id }) else {
            throw AutomationError("not_found", "No open workflow with that id (workflows.inspect lists them).")
        }
        return id
    }

    /// Both tabs of the Assets panel, as the bridge keeps them.
    static func assetsInspect() throws -> AutomationValue {
        _ = try assetsBridge()
        let store = AssetsStore.shared
        let m = store.model
        func files(_ list: AssetsList) -> AutomationValue {
            .array(store.allItems(list).map { c in
                var o: [String: AutomationValue] = [
                    "id": .string(c.id), "title": .string(c.title), "kind": .string(c.kind), "selected": .bool(c.selected),
                    "thumbnail": .bool(c.hasThumbnail || !c.peaks.isEmpty),
                ]
                if list == .output {
                    o["detail"] = .string(c.detail)
                    o["favorite"] = .bool(c.favorite)
                    o["compared"] = .bool(c.compared)
                }
                return .object(o)
            })
        }
        return [
            "tab": .string(m.tab),
            "input": [
                "query": .string(m.inputQuery), "filter": .string(m.inputFilter), "empty": .bool(m.inputEmpty),
                "folder": .string(m.inputFolder), "columns": .number(Double(store.columnCount(.input))),
                "files": files(.input),
            ],
            "output": [
                "query": .string(m.outputQuery), "favoritesOnly": .bool(m.favoritesOnly), "grid": .bool(m.gridLayout),
                "workflow": .string(m.workflow), "workflows": .array(store.workflowNames.map { .string($0) }),
                "empty": .bool(m.outputEmpty), "noMatch": .bool(m.outputNoMatch), "results": files(.output),
            ],
            "rename": m.renameShown ? ["title": .string(m.renameTitle), "name": .string(m.renameDraft)] : .null,
        ]
    }

    private static func assetsBridge() throws -> AssetsBridge {
        guard let bridge = AssetsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// A file's id (its path), and whether it is an input file (else a result).
    private static func assetID(_ a: AutomationValue) throws -> (String, Bool) {
        guard let id = a["id"].string, let cell = AssetsStore.shared.item(id) else {
            throw AutomationError("not_found", "No file with that id (assets.inspect lists them).")
        }
        let input = AssetsStore.shared.allItems(.input).contains { $0 === cell }
        let output = AssetsStore.shared.allItems(.output).contains { $0 === cell }
        guard input || output else {
            throw AutomationError("not_found", "\(id) is hidden by the panel's search or filters (assets.set clears them).")
        }
        return (id, input)
    }

    /// The presets, as the panel and the gallery show them, and the sheets.
    static func presetsInspect() throws -> AutomationValue {
        let bridge = try presetsBridge()
        let store = PresetsStore.shared
        let m = store.model
        return [
            "presets": .array(store.allItems.map { item in
                ["id": .string(item.id), "name": .string(item.name), "model": .string(item.modelName),
                 "category": .string(item.category), "available": .bool(item.available),
                 "missing": item.available ? .null : .string(item.missingLabel), "builtIn": .bool(item.isBuiltIn),
                 "thumbnail": .bool(item.hasThumbnail)]
            }),
            "gallery": [
                "shown": .bool(m.galleryShown), "query": .string(m.query),
                "matches": .array(bridge.galleryMatches.map { .string($0) }),
            ],
            "save": m.saveShown
                ? ["name": .string(m.saveName), "category": .string(m.saveCategory), "summary": .string(m.saveSummary),
                   "folder": .string(m.presetsFolder)]
                : .null,
        ]
    }

    private static func presetsBridge() throws -> PresetsBridge {
        guard let bridge = PresetsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func presetItem(_ a: AutomationValue) throws -> PresetItem {
        guard let id = a["id"].string, let item = PresetsStore.shared.item(id) else {
            throw AutomationError("not_found", "No preset with that id (presets.inspect lists them).")
        }
        return item
    }

    private static func queueBridge() throws -> QueueBridge {
        guard let bridge = QueueBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func queueRow(_ a: AutomationValue) throws -> QueueRowItem {
        guard let id = a["id"].string, let row = QueueStore.shared.item(id) else {
            throw AutomationError("not_found", "No queue row with that id (queue.inspect lists them).")
        }
        return row
    }

    private static func modelsBridge() throws -> ModelsBridge {
        guard let bridge = ModelsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    package static func did(_ ok: Bool, _ why: String) throws {
        if !ok { throw AutomationError("invalid_state", why) }
    }

    private static func catalogID(_ a: AutomationValue) throws -> String {
        guard let id = a["id"].string, ModelsBridge.entry(id) != nil else {
            throw AutomationError("not_found", "No catalog entry with that id (models.inspect lists them).")
        }
        return id
    }

    private static func folderPath(_ a: AutomationValue) throws -> String {
        guard let path = a["path"].string, !path.isEmpty else { throw AutomationError("invalid_argument", "It needs a path.") }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private static func existingPath(_ a: AutomationValue) throws -> URL {
        let path = try folderPath(a)
        guard FileManager.default.fileExists(atPath: path) else { throw AutomationError("not_found", "Nothing at \(path).") }
        return URL(fileURLWithPath: path)
    }

    /// The menu bar's item titled `title`, in whichever menu holds it.
    package static func menuItem(titled title: String) -> (NSMenu, Int)? {
        func find(_ menu: NSMenu) -> (NSMenu, Int)? {
            for (i, item) in menu.items.enumerated() {
                if item.title == title { return (menu, i) }
                if let sub = item.submenu, let found = find(sub) { return found }
            }
            return nil
        }
        return NSApp.mainMenu.flatMap(find)
    }

    private static func settingsBridge() throws -> SettingsBridge {
        guard let bridge = SettingsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// The window's model; automation can call before the window has handed it over.
    package static func ready() throws -> AppModel {
        guard let model = AppDelegate.model else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return model
    }
}
