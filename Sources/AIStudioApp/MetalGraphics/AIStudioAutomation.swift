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

    /// The window's model; automation can call before the window has handed it over.
    private static func ready() throws -> AppModel {
        guard let model = AppDelegate.model else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return model
    }
}
