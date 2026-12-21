import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The workflow canvas's commands (docs/Automation.md ▸ Workflow editor): the library's `graph.*` on the canvas's
/// `NodeGraph` (labelled `Workflow`), and `editor.*` for what its menus, bars and the Graph menu do, on their paths.
extension AIStudioAutomation {
    static var editorCommands: [String: AutomationHost.Command] {
        // The library's `graph.*` act on the canvas as it is drawn: first bring it up to date with the tab, so a
        // change main hasn't mirrored yet (an undo's selection) isn't written back over what the command does. The
        // canvas's thread hears of the mirror's writes on main's next turn: wait for it, so they reach it first.
        var commands = NodeGraphAutomation.commands.mapValues { command -> AutomationHost.Command in
            { a in
                EditorBridge.current?.mirror()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { done.resume() }
                }
                return try await command(a)
            }
        }
        let mine: [String: AutomationHost.Command] = [
            "editor.inspect": { _ in try editorInspect() },
            "editor.enterSubgraph": { a in
                let (model, bridge) = try editor()
                guard let node = a["node"].string, bridge.cards.subgraphs.contains(node) else {
                    throw AutomationError("invalid_argument", "editor.enterSubgraph needs node, a subgraph instance at this level.")
                }
                model.enterSubgraph(node)
                return try editorInspect()
            },
            "editor.exitSubgraph": { a in
                let (model, _) = try editor()
                try did(!model.editingPath.isEmpty, "The editor shows the top level.")
                model.exitSubgraph(to: a["to"].number.map(Int.init))
                return try editorInspect()
            },
            "editor.expandSubgraph": { a in
                let (_, bridge) = try editor()
                guard let node = a["node"].string, bridge.cards.subgraphs.contains(node) else {
                    throw AutomationError("invalid_argument", "editor.expandSubgraph needs node, a subgraph instance at this level.")
                }
                bridge.perform(.expandSubgraph(node))
                return try editorInspect()
            },
            "editor.collapseSubgraph": { _ in try selectionAction(.collapseToSubgraph) },
            "editor.arrange": { a in
                let (_, bridge) = try editor()
                bridge.perform(.arrange(selectionOnly: a["selectionOnly"].bool ?? false))
                return try editorInspect()
            },
            "editor.align": { a in
                guard let name = a["mode"].string,
                      let mode = AlignMode.allCases.first(where: { $0.rawValue == name || $0.title == name }) else {
                    throw AutomationError("invalid_argument", "editor.align needs mode: \(AlignMode.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                let (model, _) = try editor()
                try did(model.selection.count >= mode.minimumCount, "\(mode.title) needs \(mode.minimumCount) selected nodes.")
                return try selectionAction(.align(mode.title))
            },
            "editor.copy": { _ in try selectionAction(.copy) },
            "editor.cut": { _ in try selectionAction(.cut) },
            "editor.duplicate": { _ in try selectionAction(.duplicate) },
            "editor.group": { _ in try selectionAction(.groupSelection) },
            "editor.toggleCollapse": { _ in try selectionAction(.toggleCollapse) },
            "editor.paste": { a in
                let (model, bridge) = try editor()
                if a["connections"].bool == true {
                    model.paste(keepExternalLinks: true, undoManager: model.activeUndoManager)
                } else {
                    bridge.perform(.paste(at: try a["at"] == .null ? nil : point(a["at"])))
                }
                return try editorInspect()
            },
            "editor.undo": { _ in
                let (model, _) = try editor()
                try did(model.activeUndoManager.canUndo, "Nothing to undo.")
                model.activeUndoManager.undo()
                return try editorInspect()
            },
            "editor.redo": { _ in
                let (model, _) = try editor()
                try did(model.activeUndoManager.canRedo, "Nothing to redo.")
                model.activeUndoManager.redo()
                return try editorInspect()
            },
            "editor.view": { a in
                _ = try editor()
                let d = AppDefaults.shared
                if let style = a["wireStyle"].string {
                    guard WireStyle(rawValue: style) != nil else {
                        throw AutomationError("invalid_argument", "wireStyle is one of \(WireStyle.allCases.map(\.rawValue).joined(separator: ", ")).")
                    }
                    d.set(style, forKey: "wireStyle")
                }
                if let on = a["modelWires"].bool { d.set(on, forKey: "showModelWires") }
                if let on = a["minimap"].bool { d.set(on, forKey: "showMinimap") }
                if let on = a["snap"].bool { d.set(on, forKey: "snapToGrid") }
                return try editorInspect()
            },
            "editor.fit": { _ in
                let (_, bridge) = try editor()
                bridge.fit()
                return try editorInspect()
            },
            "editor.zoom": { a in
                let (_, bridge) = try editor()
                guard let by = a["by"].number, by > 0 else { throw AutomationError("invalid_argument", "editor.zoom needs by (a factor, 1.2 zooms in).") }
                bridge.zoom(by: Float(by))
                return try editorInspect()
            },
            "editor.palette": { a in
                let (_, bridge) = try editor()
                let at = try a["at"] == .null ? nil : point(a["at"])
                bridge.openPalette(at: at.map { GraphPoint(x: Double($0.x), y: Double($0.y)) }, wire: nil)
                if let query = a["query"].string { bridge.searchPalette(query) }
                return try editorInspect()
            },
            "editor.search": { a in
                let (model, bridge) = try editor()
                try did(model.showPalette, "The node search is not open (editor.palette).")
                guard let query = a["query"].string else { throw AutomationError("invalid_argument", "editor.search needs a query.") }
                bridge.searchPalette(query)
                return try editorInspect()
            },
            "editor.choose": { a in
                let (model, bridge) = try editor()
                try did(model.showPalette, "The node search is not open (editor.palette).")
                guard let type = a["type"].string ?? bridge.paletteTypes.first, bridge.paletteTypes.contains(type) else {
                    throw AutomationError("invalid_argument", "editor.choose needs type, one the search shows (editor.inspect's palette).")
                }
                bridge.choose(type)
                return try editorInspect()
            },
            "editor.dismiss": { _ in
                let (_, bridge) = try editor()
                bridge.closePalette()
                return try editorInspect()
            },
            "editor.groupColor": { a in
                let (model, bridge) = try editor()
                guard let id = a["group"].string, model.editorGraph.groups?.contains(where: { $0.id == id }) == true,
                      let color = a["color"].string, EditorStore.groupColors.contains(color) else {
                    throw AutomationError("invalid_argument", "editor.groupColor needs group (an id) and color: \(EditorStore.groupColors.joined(separator: ", ")).")
                }
                bridge.perform(.groupColor(id, color: color))
                return try editorInspect()
            },
            "editor.deleteGroup": { a in
                let (model, bridge) = try editor()
                guard let id = a["group"].string, model.editorGraph.groups?.contains(where: { $0.id == id }) == true else {
                    throw AutomationError("invalid_argument", "editor.deleteGroup needs group, an id at this level.")
                }
                bridge.perform(.deleteGroup(id, withNodes: a["withNodes"].bool ?? false))
                return try editorInspect()
            },
            "editor.addOn": { a in
                let (model, bridge) = try editor()
                let entries = model.addOnEntries()
                guard let index = a["index"].number.map(Int.init) ?? a["title"].string.flatMap({ t in entries.firstIndex { $0.title == t } }),
                      entries.indices.contains(index) else {
                    throw AutomationError("invalid_argument", "editor.addOn needs index or title, one of \(entries.map(\.title).joined(separator: ", ")).")
                }
                try did(entries[index].enabled, "\(entries[index].title) can't be added to this workflow now.")
                bridge.perform(.addOn(index))
                return try editorInspect()
            },
            "editor.drop": { a in
                let (_, bridge) = try editor()
                let at = try point(a["at"])
                if let type = a["node"].string {
                    bridge.perform(.dropNode(type, at: at))
                } else if let paths = a["files"].array?.compactMap(\.string), !paths.isEmpty {
                    bridge.perform(.dropFiles(paths.map { URL(fileURLWithPath: $0) }, at: at, onto: a["onto"].string))
                } else {
                    throw AutomationError("invalid_argument", "editor.drop needs at ([x, y]) and node (a type) or files (paths).")
                }
                return try editorInspect()
            },
        ]
        commands.merge(mine) { _, new in new }
        commands.merge(Self.inspectorCommands) { _, new in new }
        commands.merge(Self.resultsCommands) { _, new in new }
        commands.merge(Self.sheetsCommands) { _, new in new }
        commands.merge(Self.windowCommands) { _, new in new }
        commands.merge(Self.welcomeCommands) { _, new in new }
        commands.merge(Self.libraryAddCommands) { _, new in new }
        commands.merge(Self.sessionsCommands) { _, new in new }
        commands.merge(Self.languageModelsCommands) { _, new in new }
        commands.merge(Self.charactersCommands) { _, new in new }
        commands.merge(Self.promptBuilderCommands) { _, new in new }
        commands.merge(Self.moviesCommands) { _, new in new }
        commands.merge(Self.viewer3DCommands) { _, new in new }
        commands.merge(Self.objects3DCommands) { _, new in new }
        commands.merge(Self.chatCommands) { _, new in new }
        commands.merge(Self.sideCommands) { _, new in new }
        commands.merge(Self.agentSettingsCommands) { _, new in new }
        commands.merge(Self.widgetCommands) { _, new in new }
        commands.merge(Self.alertCommands) { _, new in new }
        // The library's image.*, mask.* and media.*: the results pane's and the viewer's pictures (`Result`,
        // `Viewer`), the mask editor's painter, and their players, through the paths their pointers take.
        commands.merge(MediaAutomation.commands) { _, new in new }
        return commands
    }

    /// The canvas as the bridge mirrors it: the level, the selection, the settings and the node search.
    static func editorInspect() throws -> AutomationValue {
        let (model, bridge) = try editor()
        let m = EditorStore.shared.model
        return [
            "tab": .string(model.active.id.uuidString),
            "path": .array(model.editingPath.map { .string($0) }),
            "breadcrumbs": .array(m.breadcrumbs.map { .string($0) }),
            "nodes": .array(m.nodes.map { n in
                ["id": .string(n.id), "title": .string(n.content.title), "subgraph": .bool(bridge.cards.subgraphs.contains(n.id))]
            }),
            "links": .number(Double(m.links.count)),
            "groups": .array(m.groups.map { ["id": .string($0.id), "title": .string($0.title), "color": .string(GraphCards.groupColor($0.hue))] }),
            "selection": .array(model.selection.sorted().map { .string($0) }),
            "selectedGroup": model.selectedGroup.map(AutomationValue.string) ?? .null,
            "viewport": ["zoom": .number(Double(m.viewport.zoom)), "offset": .array([.number(Double(m.viewport.offset.x)), .number(Double(m.viewport.offset.y))])],
            "wireStyle": .string(m.wireStyle.rawValue), "modelWires": .bool(m.hiddenWireTypes.isEmpty),
            "minimap": .bool(AppDefaults.shared.object(forKey: "showMinimap") as? Bool ?? true), "minimapShown": .bool(m.minimap),
            "snap": .bool(m.snaps),
            "addOns": .array(m.addOns.map { ["title": .string($0.title), "enabled": .bool($0.enabled)] }),
            "palette": [
                "shown": .bool(m.paletteShown), "query": .string(m.paletteQuery), "wire": m.paletteWire.map(AutomationValue.string) ?? .null,
                "types": .array(bridge.paletteTypes.prefix(40).map { .string($0) }),
            ],
            "undo": model.activeUndoManager.canUndo ? .string(model.activeUndoManager.undoActionName) : .null,
        ]
    }

    /// `[x, y]`, graph points.
    private static func point(_ v: AutomationValue) throws -> SIMD2<Float> {
        guard let xy = v.array, xy.count == 2, let x = xy[0].number, let y = xy[1].number else {
            throw AutomationError("invalid_argument", "A point is [x, y], in graph points.")
        }
        return SIMD2(Float(x), Float(y))
    }

    private static func selectionAction(_ action: EditorAction) throws -> AutomationValue {
        let (model, bridge) = try editor()
        try did(!model.selection.isEmpty, "No nodes are selected (graph.select).")
        bridge.perform(action)
        return try editorInspect()
    }

    private static func editor() throws -> (AppModel, EditorBridge) {
        let model = try ready()
        return (model, try editorBridge())
    }

    private static func editorBridge() throws -> EditorBridge {
        guard let bridge = EditorBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }
}
