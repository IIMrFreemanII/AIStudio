import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGSurfaces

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
            "settings.open": { _ in
                _ = try ready()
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
        ]
    }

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

    private static func settingsBridge() throws -> SettingsBridge {
        guard let bridge = SettingsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// The window's model; automation can call before the window has handed it over.
    private static func ready() throws -> AppModel {
        guard let model = AppDelegate.model else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return model
    }
}
