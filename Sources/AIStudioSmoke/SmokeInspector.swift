import AIStudioAppCore
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGSurfaces

extension SmokeTest {
    /// The inspector (MetalGraphics): the bridge describes the workflow, a node, a group or several nodes, and
    /// `inspector.set` and `inspector.press` do what its rows' controls do, one undo step each.
    @MainActor
    static func checkInspector(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard InspectorBridge.current != nil else { return check(false, "the window's model has an inspector bridge") }
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        func labels(_ r: AutomationValue?) -> [String] { r?["rows"].array?.compactMap { $0["label"].string } ?? [] }
        let tab = model.newTab()
        defer { model.closeTab(tab.id) }
        model.selection = []
        await settle()

        // Nothing selected: the workflow.
        let r = await run("inspector.inspect", .object([:]))
        check(labels(r).contains("Name") && labels(r).contains("Batch"), "with nothing selected it shows the workflow")
        _ = await run("inspector.set", ["label": "Name", "value": "Inspected"])
        check(model.active.name.hasPrefix("Inspected"), "inspector.set renames the workflow")
        _ = await run("inspector.set", ["label": "Batch", "value": 3])
        check(model.batchCount == 3, "the Batch stepper sets the batch")
        _ = await run("inspector.set", ["label": "Batch", "value": 1])
        let random = model.randomizeSeed
        _ = await run("inspector.set", ["label": "Randomize seed each run", "value": .bool(!random)])
        check(model.randomizeSeed == !random, "the switch sets Randomize seed")
        model.randomizeSeed = random

        // A node: its title, its extras and its inputs.
        guard let sampler = model.editorGraph.nodes.first(where: { $0.type == "Sampler" }) else {
            return check(false, "the new tab has a Sampler")
        }
        model.selection = [sampler.id]
        await settle()
        let n = await run("inspector.inspect", .object([:]))
        check(labels(n).contains("Title") && labels(n).contains("seed"), "a node shows its title and its inputs")
        _ = await run("inspector.set", ["label": "seed", "value": "99"])
        check(model.editorLiteral(sampler.id, "seed") == .int(99), "a number field sets the input")
        _ = await run("inspector.set", ["label": "seed", "value": "lots"])
        check(model.editorLiteral(sampler.id, "seed") == .int(99), "a value that isn't a number is refused")
        _ = await run("inspector.press", ["label": "seed", "button": "random"])
        check(model.editorLiteral(sampler.id, "seed") != .int(99), "Random picks a new seed")
        _ = await run("inspector.set", ["label": "Title", "value": "My Sampler"])
        check(model.editorGraph[sampler.id]?.title == "My Sampler", "the Title field renames the node")
        if let encode = model.editorGraph.nodes.first(where: { $0.type == "TextEncode" }) {
            model.selection = [encode.id]
            await settle()
            let e = await run("inspector.inspect", .object([:]))
            check(labels(e).contains("Prompt Tools") && labels(e).contains("Style"), "Text Encode shows its prompt tools")
        }
        if let loader = model.editorGraph.nodes.first(where: { $0.type == "LoadModel" }) {
            model.selection = [loader.id]
            await settle()
            check(labels(await run("inspector.inspect", .object([:]))).contains("Model"), "Load Model shows its model menu")
        }
        do {
            _ = try await commands["inspector.set"]!(["label": "No such row", "value": "1"])
            check(false, "inspector.set refuses an unknown row")
        } catch let error as AutomationError {
            check(error.code == "not_found", "inspector.set refuses an unknown row (\(error.code))")
        } catch {
            check(false, "inspector.set: \(error)")
        }

        // Several nodes, then a group.
        model.selection = Set(model.editorGraph.nodes.prefix(2).map(\.id))
        await settle()
        check(labels(await run("inspector.inspect", .object([:]))).contains("2 nodes selected"), "several nodes: it says how many")
        model.selection = [sampler.id]
        _ = await run("editor.group", .object([:]))
        await settle()
        if let group = model.selectedGroup {
            let g = await run("inspector.inspect", .object([:]))
            check(labels(g).contains("Color") && labels(g).contains("Nodes inside"), "a group shows its title, colour and count")
            _ = await run("inspector.set", ["label": "Color", "value": "red"])
            check(model.editorGraph.groups?.first { $0.id == group }?.color == "red", "the Color menu colours the group")
            _ = await run("inspector.press", ["id": "group.delete", "button": "delete"])
            check(model.editorGraph.groups?.contains { $0.id == group } != true, "Delete Group deletes it")
        } else {
            check(false, "a group to inspect")
        }
        model.selection = []
    }
}
