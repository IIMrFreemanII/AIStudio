import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import PromptStudio

extension SmokeTest {
    /// The Prompt Builder on MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.9): a Cloud SDXL node's
    /// Prompt Builder… opens the sheet in the main window's tree, writing for the node's model; its fields, chips and
    /// look write the prompt; Copy, Use in Node (one undo step), Engine Chat… (the prompt dock) and Cancel do what
    /// their buttons do; the draft is kept in the defaults. Generate ▸ Prompt Builder… opens the window, whose model
    /// menu, Clear All and Refine in Chat work; a preview without a GPU server says so. What the check makes goes.
    @MainActor
    static func checkPromptBuilder(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        let chatsBefore = Set(model.chatsModel.chats.map(\.id))
        let pasteboard = NSPasteboard.general.string(forType: .string)
        let wf = model.active
        let nodeID = "smoke-prompt-builder"
        defer {
            model.promptBuilderTarget = nil
            model.closePromptDock()
            for chat in model.chatsModel.chats where !chatsBefore.contains(chat.id) { model.chatsModel.deleteChat(chat.id) }
            wf.graph.nodes.removeAll { $0.id == nodeID }
            NSPasteboard.general.clearContents()
            if let pasteboard { NSPasteboard.general.setString(pasteboard, forType: .string) }
        }
        func refuses(_ name: String, _ args: AutomationValue, _ code: String, _ what: String) async {
            do {
                _ = try await commands[name]!(args)
                check(false, what)
            } catch let error as AutomationError {
                check(error.code == code, "\(what) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }

        // A Cloud SDXL node, and its Prompt Builder….
        wf.graph.nodes.append(GraphNode(id: nodeID, type: "RemoteSDXL", inputs: ["prompt": .value(.string("old prompt"))],
                                        position: GraphPoint(x: 40, y: 40)))
        await refuses("promptBuilder.use", .object([:]), "invalid_state", "promptBuilder.use refuses with no builder open")
        var r = await run("promptBuilder.open", ["node": .string(nodeID)])
        let sheet = r?["sheet"]
        check(sheet?["shown"].bool == true && sheet?["node"].string == nodeID && model.windowAlerts.pending == nil,
              "the node's Prompt Builder… opens the sheet in the window's tree, not a SwiftUI sheet")
        check(sheet?["model"].string == "sdxl" && sheet?["locked"].bool == true, "the sheet writes for the node's model")
        check(ScreenAnchors.contains("prompt-builder-engine-chat"), "Engine Chat… is the prompt-builder-engine-chat anchor")
        await refuses("promptBuilder.choose", ["model": "flux"], "invalid_state", "the sheet's model can't change")

        // The fields, chips and look write the prompt.
        r = await run("promptBuilder.set", ["clear": true])
        r = await run("promptBuilder.set", ["isPerson": true, "gender": "man", "age": 41, "subject": "a lighthouse keeper",
                                            "action": "reading by the window", "avoid": "text, watermark"])
        check(r?["sheet"]["prompt"].string?.contains("41-year-old") == true && r?["sheet"]["prompt"].string?.contains("lighthouse keeper") == true,
              "the fields write the prompt")
        check(r?["sheet"]["negative"].string?.contains("watermark") == true,
              "Keep out goes in the negative (avoid \(r?["sheet"]["avoid"] ?? .null), negative \(r?["sheet"]["negative"] ?? .null))")
        let group = r?["sheet"]["groups"].array?.first
        if let chip = group?["chips"].array?.first?.string {
            r = await run("promptBuilder.choose", ["chips": .array([.string(chip)])])
            let picked = r?["sheet"]["picks"][String(chip.split(separator: "/")[0])].array?.compactMap(\.string) ?? []
            check(picked.contains(String(chip.split(separator: "/")[1])), "a chip picks its choice (\(chip))")
        } else {
            check(false, "the sheet lists the catalog's chip groups")
        }
        r = await run("promptBuilder.choose", ["look": true, "traits": ["hairColor/auburn"]])
        check(r?["sheet"]["lookOpen"].bool == true && r?["sheet"]["traits"]["hairColor"].array?.first?.string == "auburn",
              "the look opens and its chips pick")
        await refuses("promptBuilder.choose", ["chips": ["nope/nothing"]], "invalid_state", "an unknown chip is refused")
        let stored = AppDefaults.shared.string(forKey: PromptBuilderDraft.storageKey) ?? ""
        check(stored.contains("lighthouse keeper"), "the draft is kept in the defaults")

        // Copy, then Use in Node: one undo step.
        r = await run("promptBuilder.copy", ["what": "prompt"])
        let prompt = r?["sheet"]["prompt"].string ?? ""
        check(r?["sheet"]["copied"].string == "prompt" && NSPasteboard.general.string(forType: .string) == prompt, "Copy Prompt copies it")
        r = await run("promptBuilder.use", .object([:]))
        func nodePrompt() -> String? {
            if case .value(.string(let s))? = model.active.graph[nodeID]?.inputs["prompt"] { return s }
            return nil
        }
        check(r?["sheet"]["shown"].bool == false && model.promptBuilderTarget == nil, "Use in Node closes the sheet")
        check(nodePrompt() == prompt, "Use in Node writes the prompt into the node")
        model.activeUndoManager.undo()
        check(nodePrompt() == "old prompt", "and one undo takes it back")

        // Engine Chat… and Cancel.
        r = await run("promptBuilder.open", ["node": .string(nodeID)])
        check(r?["sheet"]["subject"].string == "a lighthouse keeper", "the sheet opens on the kept draft")
        r = await run("promptBuilder.engineChat", .object([:]))
        check(r?["sheet"]["shown"].bool == false && model.promptDock?.promptTarget?.id == nodeID,
              "Engine Chat… closes the sheet and opens the prompt dock for the node")
        model.closePromptDock()
        _ = await run("promptBuilder.open", ["node": .string(nodeID)])
        r = await run("promptBuilder.close", .object([:]))
        check(r?["sheet"]["shown"].bool == false && model.promptBuilderTarget == nil, "Cancel closes the sheet")

        // The window, from the menu.
        r = await run("promptBuilder.open", .object([:]))
        try? await Task.sleep(for: .milliseconds(400))
        r = await run("promptBuilder.inspect", .object([:]))
        check(r?["window"]["open"].bool == true && NSApp.windows.contains { $0.isVisible && $0.title == "Prompt Builder" },
              "Generate ▸ Prompt Builder… opens the window")
        r = await run("promptBuilder.choose", ["builder": "window", "model": "flux"])
        check(r?["window"]["model"].string == "flux" && r?["window"]["locked"].bool == false, "the window's Write for menu picks the model")
        r = await run("promptBuilder.set", ["builder": "window", "clear": true])
        check(r?["window"]["model"].string == "flux" && r?["window"]["subject"].string == "", "Clear All keeps the model")
        r = await run("promptBuilder.set", ["builder": "window", "isPerson": false, "subject": "a red fox", "place": "snowy woods"])
        check(r?["window"]["prompt"].string?.contains("red fox") == true, "the window writes the prompt")
        await refuses("promptBuilder.preview", ["builder": "window", "action": "compare"], "invalid_state", "Compare needs two previews")
        if model.promptsModel.gpuServerIDs.isEmpty {
            _ = await run("promptBuilder.preview", ["builder": "window", "action": "start"])
            var error = ""
            for _ in 0 ..< 20 {
                try? await Task.sleep(for: .milliseconds(100))
                error = PromptBuilderBridge.window?.store.form.previewError ?? ""
                if !error.isEmpty { break }
            }
            check(!error.isEmpty && PromptBuilderBridge.window?.store.form.running == false, "a preview without a GPU server says why")
        }
        let chats = model.chatsModel.chats.count
        r = await run("promptBuilder.refine", ["builder": "window"])
        check(model.chatsModel.chats.count == chats + 1 && model.chatsModel.chats.contains { $0.draft.contains("red fox") },
              "Refine in Chat opens a prompt chat with the prompt")
        r = await run("promptBuilder.close", ["builder": "window"])
        try? await Task.sleep(for: .milliseconds(400))
        check(!NSApp.windows.contains { $0.isVisible && $0.title == "Prompt Builder" }, "promptBuilder.close closes the window")
    }
}
