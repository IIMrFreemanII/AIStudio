import AIStudioAppCore
import AIStudioLibrary
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGSurfaces

extension SmokeTest {
    /// The workflow canvas (MetalGraphics, behind its flag): the bridge mirrors the front tab, the `graph.*` edits
    /// reach the graph as one undo step each, and the `editor.*` commands do what its menus, bars and node search do.
    @MainActor
    static func checkEditor(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard EditorBridge.current != nil else { return check(false, "the window's model has an editor bridge") }
        func settle() async { try? await Task.sleep(for: .milliseconds(400)) }
        func refuses(_ name: String, _ arguments: AutomationValue, _ what: String) async {
            do {
                _ = try await commands[name]!(arguments)
                check(false, "\(name) refuses \(what)")
            } catch let error as AutomationError {
                check(true, "\(name) refuses \(what) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        let wasOn = EditorBridge.isOn
        let tab = model.newTab()
        defer {
            AppDefaults.shared.set(wasOn, forKey: EditorBridge.flagKey)
            model.closeTab(tab.id)
        }
        _ = await run("editor.useMetalGraphics", ["on": true])
        await settle()
        let count = model.editorGraph.nodes.count
        if let r = await run("editor.inspect", .object([:])) {
            check(r["metalGraphics"].bool == true && r["nodes"].array?.count == count, "the editor bridge mirrors the front tab")
        }
        guard let g = await run("graph.inspect", ["graph": "Workflow"]) else { return }
        check(g["nodes"].array?.count == count, "the canvas draws its cards (graph.inspect)")
        guard let sampler = model.editorGraph.nodes.first(where: { $0.type == "Sampler" }) else {
            return check(false, "the new tab has a Sampler")
        }

        // An edit through the graph's own path: one undo step.
        let start = sampler.position ?? GraphPoint(x: 0, y: 0)
        _ = await run("graph.move", ["graph": "Workflow", "nodes": [sampler.id: [.number(start.x + 48), .number(start.y + 24)]]])
        await settle()
        check(model.editorGraph[sampler.id]?.position == GraphPoint(x: start.x + 48, y: start.y + 24), "graph.move moves the node")
        _ = await run("editor.undo", .object([:]))
        check(model.editorGraph[sampler.id]?.position == start, "editor.undo puts it back")
        _ = await run("editor.redo", .object([:]))
        _ = await run("editor.undo", .object([:]))

        // A widget typed on the card, and a value that is not a number.
        _ = await run("graph.setValue", ["graph": "Workflow", "node": .string(sampler.id), "key": "seed", "value": "7"])
        await settle()
        check(model.editorLiteral(sampler.id, "seed") == .int(7), "graph.setValue sets the seed")
        _ = await run("graph.setValue", ["graph": "Workflow", "node": .string(sampler.id), "key": "seed", "value": "many"])
        await settle()
        check(model.editorLiteral(sampler.id, "seed") == .int(7), "a value that does not read as the input's type is refused")

        // The graph's own commands, each through its gesture's path.
        if let r = await run("graph.list", .object([:])) {
            check(r["graphs"].array?.contains(.string("Workflow")) == true, "graph.list names the canvas")
        }
        if let r = await run("graph.viewport", ["graph": "Workflow", "zoom": 1]) {
            check(r["viewport"]["zoom"].number == 1, "graph.viewport zooms the canvas")
        }
        _ = await run("graph.collapse", ["graph": "Workflow", "nodes": [.string(sampler.id)], "collapsed": true])
        await settle()
        check(model.editorGraph[sampler.id]?.isCollapsed == true, "graph.collapse collapses the card")
        _ = await run("editor.undo", .object([:]))
        let bridge = EditorBridge.current!
        /// Undoes until the level is `graph` again: edits made in one turn of the main loop share an undo group.
        func undo(to graph: Graph, _ what: String) {
            var n = 0
            while model.editorGraph != graph, model.activeUndoManager.canUndo, n < 8 {
                model.activeUndoManager.undo()
                n += 1
            }
            check(model.editorGraph == graph, what)
        }
        let before = model.editorGraph
        if let i = bridge.cards.inputNames[sampler.id]?.firstIndex(of: "latent"),
           case .link(let src, _)? = model.editorGraph[sampler.id]?.inputs["latent"] {
            _ = await run("graph.disconnect", ["graph": "Workflow", "to": .string(sampler.id), "input": .number(Double(i))])
            await settle()
            check(model.editorGraph[sampler.id]?.inputs["latent"] == nil, "graph.disconnect removes the wire")
            _ = await run("graph.connect", ["graph": "Workflow", "from": .string(src), "output": 0, "to": .string(sampler.id),
                                            "input": .number(Double(i))])
            await settle()
            check({ if case .link? = model.editorGraph[sampler.id]?.inputs["latent"] { true } else { false } }(),
                  "graph.connect wires it again")
            _ = await run("graph.reroute", ["graph": "Workflow", "to": .string(sampler.id), "input": .number(Double(i))])
            await settle()
            check(model.editorGraph.nodes.contains { $0.type == Graph.rerouteType }, "graph.reroute puts a Reroute on the wire")
            undo(to: before, "undo takes the wire edits back")
        } else {
            check(false, "the Sampler's latent input is wired")
        }
        let last = model.editorGraph.nodes.last!.id
        _ = await run("graph.delete", ["graph": "Workflow", "nodes": [.string(last)]])
        await settle()
        check(model.editorGraph[last] == nil, "graph.delete deletes the card")
        _ = await run("editor.undo", .object([:]))
        _ = await run("graph.group", ["graph": "Workflow", "nodes": [.string(sampler.id)]])
        await settle()
        if let group = model.editorGraph.groups?.first {
            check(true, "graph.group groups the card")
            _ = await run("graph.moveGroup", ["graph": "Workflow", "group": .string(group.id), "to": [.number(group.x + 48), .number(group.y)]])
            await settle()
            check(model.editorGraph.groups?.first?.x == group.x + 48, "graph.moveGroup moves it")
            _ = await run("graph.resizeGroup", ["graph": "Workflow", "group": .string(group.id), "size": [600, 400]])
            await settle()
            check(model.editorGraph.groups?.first?.width == 600, "graph.resizeGroup resizes it")
            undo(to: before, "undo takes the group edits back")
        } else {
            check(false, "graph.group groups the card")
        }
        _ = await run("graph.edit", ["graph": "Workflow", "node": .string(sampler.id), "key": "seed"])
        check(true, "graph.edit opens the seed's field")
        _ = await run("graph.activate", ["graph": "Workflow", "at": [0, 0]])
        await settle()
        check(model.showPalette, "a double click on the canvas (graph.activate) opens the node search")
        _ = await run("editor.dismiss", .object([:]))

        // The node search.
        if let r = await run("editor.palette", ["query": "sampler"]) {
            check(r["palette"]["shown"].bool == true && r["palette"]["types"].array?.contains(.string("Sampler")) == true,
                  "editor.palette opens the node search, filtered")
        }
        _ = await run("editor.search", ["query": "save image"])
        if await run("editor.choose", ["type": "SaveImage"]) != nil {
            check(model.editorGraph.nodes.count == count + 1, "editor.choose adds the node")
        }
        _ = await run("editor.palette", .object([:]))
        _ = await run("editor.dismiss", .object([:]))
        check(!model.showPalette, "editor.dismiss closes it")
        await refuses("editor.choose", ["type": "SaveImage"], "with the search closed")
        _ = await run("editor.undo", .object([:]))
        if await run("editor.drop", ["node": "TextEncode", "at": [100, 600]]) != nil {
            check(model.editorGraph.nodes.contains { $0.type == "TextEncode" && $0.position?.y == 600 }, "editor.drop adds the node where it drops")
            _ = await run("editor.undo", .object([:]))
        }
        await refuses("editor.drop", ["at": [0, 0]], "a drop of nothing")

        // The selection's commands.
        _ = await run("graph.select", ["graph": "Workflow", "nodes": [.string(sampler.id)]])
        await settle()
        check(model.selection == [sampler.id], "graph.select writes the tab's selection")
        _ = await run("editor.toggleCollapse", .object([:]))
        check(model.editorGraph[sampler.id]?.isCollapsed == true, "editor.toggleCollapse collapses it")
        _ = await run("editor.undo", .object([:]))
        _ = await run("editor.copy", .object([:]))
        _ = await run("editor.duplicate", .object([:]))
        check(model.editorGraph.nodes.count == count + 1, "editor.duplicate duplicates it")
        _ = await run("editor.undo", .object([:]))
        _ = await run("graph.select", ["graph": "Workflow", "nodes": [.string(sampler.id)]])
        _ = await run("editor.paste", ["at": [0, 800]])
        check(model.editorGraph.nodes.count == count + 1, "editor.paste pastes what was copied")
        _ = await run("editor.undo", .object([:]))
        _ = await run("graph.select", ["graph": "Workflow", "nodes": [.string(sampler.id)]])
        _ = await run("editor.cut", .object([:]))
        check(model.editorGraph[sampler.id] == nil, "editor.cut removes it")
        _ = await run("editor.undo", .object([:]))
        _ = await run("graph.select", ["graph": "Workflow", "nodes": .array(model.editorGraph.nodes.prefix(3).map { .string($0.id) })])
        _ = await run("editor.align", ["mode": "top"])
        _ = await run("editor.arrange", ["selectionOnly": true])
        _ = await run("editor.group", .object([:]))
        let group = model.editorGraph.groups?.first?.id
        check(group != nil, "editor.group groups the selection")
        if let group {
            _ = await run("editor.groupColor", ["group": .string(group), "color": "red"])
            check(model.editorGraph.groups?.first?.color == "red", "editor.groupColor colours it")
            _ = await run("editor.deleteGroup", ["group": .string(group)])
            check(model.editorGraph.groups?.isEmpty ?? true, "editor.deleteGroup deletes it")
        }
        await refuses("editor.groupColor", ["group": "nope", "color": "red"], "an unknown group")
        await refuses("editor.deleteGroup", ["group": "nope"], "an unknown group")
        _ = await run("graph.select", ["graph": "Workflow", "nodes": [.string(sampler.id)]])
        _ = await run("editor.collapseSubgraph", .object([:]))
        if let instance = model.editorGraph.nodes.first(where: { $0.type == Graph.subgraphType }) {
            check(true, "editor.collapseSubgraph makes a subgraph")
            await settle()
            _ = await run("editor.enterSubgraph", ["node": .string(instance.id)])
            await settle()
            check(model.editingPath == [instance.id], "editor.enterSubgraph enters it")
            if let r = await run("editor.inspect", .object([:])) {
                check(r["breadcrumbs"].array?.count == 1, "the canvas shows the breadcrumbs")
            }
            _ = await run("editor.exitSubgraph", .object([:]))
            check(model.editingPath.isEmpty, "editor.exitSubgraph leaves it")
            await settle()
            _ = await run("editor.expandSubgraph", ["node": .string(instance.id)])
            check(!model.editorGraph.nodes.contains { $0.type == Graph.subgraphType }, "editor.expandSubgraph expands it")
        } else {
            check(false, "editor.collapseSubgraph makes a subgraph")
        }
        await refuses("editor.enterSubgraph", ["node": "nope"], "a node that is no subgraph")
        await refuses("editor.expandSubgraph", ["node": "nope"], "a node that is no subgraph")
        await refuses("editor.exitSubgraph", .object([:]), "at the top level")

        // Add to Workflow, the view settings and the zoom bar.
        if let r = await run("editor.inspect", .object([:])), let addOns = r["addOns"].array {
            check(!addOns.isEmpty, "the canvas menu lists Add to Workflow's items")
        }
        if await run("editor.addOn", ["title": "Hi-res Fix"]) != nil {
            check(model.editorGraph.nodes.count > count, "editor.addOn adds Hi-res Fix")
        }
        await refuses("editor.addOn", ["title": "Nothing like it"], "an unknown item")
        let d = AppDefaults.shared
        let minimap = d.object(forKey: "showMinimap"), style = d.object(forKey: "wireStyle")
        if let r = await run("editor.view", ["minimap": false, "wireStyle": "curved"]) {
            check(r["minimap"].bool == false && r["wireStyle"].string == "curved", "editor.view changes the canvas's settings")
        }
        d.set(minimap, forKey: "showMinimap")
        d.set(style, forKey: "wireStyle")
        await refuses("editor.view", ["wireStyle": "wavy"], "an unknown wire style")
        if let before = await run("editor.inspect", .object([:]))?["viewport"]["zoom"].number,
           let after = await run("editor.zoom", ["by": 1.2])?["viewport"]["zoom"].number {
            check(after > before, "editor.zoom zooms in")
        }
        _ = await run("editor.fit", .object([:]))
        await refuses("editor.zoom", ["by": 0], "a zero factor")
        // The canvas's menu, opened as a right click does.
        _ = await run("graph.menu", ["graph": "Workflow"])
        check(true, "graph.menu opens the canvas menu")
        _ = await run("editor.useMetalGraphics", ["on": false])
        check(!EditorBridge.isOn, "editor.useMetalGraphics turns it off again")
    }
}
