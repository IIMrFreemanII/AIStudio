import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGStudios
import MovieCore
import PromptStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Prompt Builder's commands (docs/Automation.md ▸ Prompt Builder), on the paths its controls take: the window
/// (Generate ▸ Prompt Builder…) and the main window's sheet for one node (the inspector's Prompt Builder… button).
/// `builder` names which ("window" or "sheet"); without it, the sheet when it is up, else the window. A preview runs
/// real (paid) GPU work: `promptBuilder.preview` starts it only as the Preview button does, with a GPU server.
extension AIStudioAutomation {
    static var promptBuilderCommands: [String: AutomationHost.Command] {
        [
            "promptBuilder.inspect": { _ in try promptBuilderInspect() },
            "promptBuilder.open": { a in
                let model = try ready()
                PromptBuilderBridge.ensure(model: model)
                if let id = a["node"].string {
                    // The inspector's Prompt Builder… for a Cloud GPU node.
                    guard let node = model.active.graph[id] else { throw AutomationError("not_found", "No node \(id) in the tab in front.") }
                    guard let target = InspectorBridge.promptBuilderTarget(model, node) else {
                        throw AutomationError("invalid_state", "\(id) takes no prompt the Prompt Builder writes.")
                    }
                    if case .link? = node.inputs["prompt"] { throw AutomationError("invalid_state", "\(id)'s prompt is wired.") }
                    model.promptBuilderTarget = target
                } else {
                    // Generate ▸ Prompt Builder… (⌥⌘P), as the user opens it.
                    guard let (menu, index) = menuItem(titled: "Prompt Builder…") else {
                        throw AutomationError("not_found", "The menu bar has no Prompt Builder… item.")
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    menu.performActionForItem(at: index)
                    try await Task.sleep(for: .milliseconds(300))
                }
                return try await promptBuilderSettled()
            },
            "promptBuilder.set": { a in
                let bridge = try promptBuilder(a)
                let f = bridge.store.form
                // The fields, switches, pickers and steppers, as they write.
                if let v = a["subject"].string { f.subject = v }
                if let v = a["action"].string { f.action = v }
                if let v = a["place"].string { f.place = v }
                if let v = a["text"].string { f.text = v }
                if let v = a["triggerWords"].string { f.triggerWords = v }
                if let v = a["avoid"].string { f.avoid = v }
                if let v = a["isPerson"].bool { f.isPerson = v }
                if let v = a["gender"].string {
                    try did(["woman", "man", "person"].contains(v), "gender is woman, man or person.")
                    f.gender = v
                }
                if let v = a["age"].number { f.age = Int(v) }
                if let v = a["faceReference"].bool { f.faceReference = v }
                if let v = a["aspect"].string {
                    try did(PromptPreview.Aspect(rawValue: v) != nil, "aspect is portrait, square or landscape.")
                    f.aspect = v
                }
                if let v = a["keepSeed"].bool { f.keepSeed = v }
                if let v = a["fast"].bool { f.fast = v }
                if let v = a["adult"].bool { bridge.store.lists.form.adult = v }
                if let s = a["loraStrength"].object, let i = s["index"]?.number, let v = s["value"]?.number {
                    guard let item: BuilderLoRAItem = bridge.store.lists.item("lora:\(Int(i))") else {
                        throw AutomationError("invalid_argument", "No LoRA row \(Int(i)).")
                    }
                    item.strength = min(max(v, -1), 2)
                }
                bridge.fieldsChanged()
                // Start from: a saved character's id, or "" for none.
                if let v = a["character"].string {
                    try did(bridge.perform(.setCharacter(v)), "No character with that id (characters.inspect lists them).")
                }
                // Clear All.
                if a["clear"].bool == true { bridge.perform(.clearAll) }
                return try await promptBuilderSettled()
            },
            "promptBuilder.choose": { a in
                let bridge = try promptBuilder(a)
                // Write for (a model's raw value; the sheet's is the node's).
                if let v = a["model"].string {
                    try did(bridge.perform(.setModel(v)), "The sheet writes for its node's model, or no model \(v) (promptBuilder.inspect's models).")
                }
                // The catalog's chips ("group/choice"), a place chip, the look's fold, its chips and sections.
                for c in a["chips"].array?.compactMap(\.string) ?? [] {
                    try did(bridge.perform(.toggleChoice(c)), "No chip \(c) for this model (group/choice, as promptBuilder.inspect's groups).")
                }
                if let p = a["place"].string { try did(bridge.perform(.pickPlace(p)), "No place chip \(p).") }
                if let open = a["look"].bool, open != bridge.store.form.lookOpen { bridge.perform(.toggleLook) }
                for t in a["traits"].array?.compactMap(\.string) ?? [] {
                    try did(bridge.perform(.toggleTrait(t)), "No look option \(t) (category/option).")
                }
                if let s = a["section"].string { try did(bridge.perform(.toggleSection(s)), "No look section \(s) (hair, face, body, style).") }
                // The LoRAs: Add LoRA, a row's menu, its Remove.
                if a["addLoRA"].bool == true { try did(bridge.perform(.addLoRA), "No LoRA of this model's family in the Models library, or the most already.") }
                if let s = a["setLoRA"].object, let i = s["index"]?.number, let id = s["id"]?.string {
                    try did(bridge.perform(.setLoRA(Int(i), id)), "No LoRA row \(Int(i)), or \(id) doesn't fit the model.")
                }
                if let i = a["removeLoRA"].number { try did(bridge.perform(.removeLoRA(Int(i))), "No LoRA row \(Int(i)).") }
                // The preview's fine-tune menu ("" is the base model) and its dice.
                if let v = a["fineTune"].string { try did(bridge.perform(.setFineTune(v)), "This model takes no fine-tune.") }
                if a["newSeed"].bool == true { bridge.perform(.newSeed) }
                return try await promptBuilderSettled()
            },
            "promptBuilder.copy": { a in
                let bridge = try promptBuilder(a)
                switch a["what"].string ?? "prompt" {
                case "prompt": try did(bridge.perform(.copyPrompt), "Nothing is written yet.")
                case "negative": try did(bridge.perform(.copyNegative), "No negative is written.")
                default: throw AutomationError("invalid_argument", "what is prompt or negative.")
                }
                return try await promptBuilderSettled()
            },
            "promptBuilder.use": { a in
                let bridge = try promptBuilder(a)
                // The sheet's Use in Node: one undo step, then the sheet closes.
                try did(bridge.perform(.use), "Use in Node is the sheet's, with a prompt written.")
                return try await promptBuilderSettled()
            },
            "promptBuilder.refine": { a in
                let bridge = try promptBuilder(a)
                // The window's Refine in Chat: a new prompt chat with this prompt.
                try did(bridge.perform(.refine), "Refine in Chat is the window's, with a prompt written.")
                return try await promptBuilderSettled()
            },
            "promptBuilder.engineChat": { a in
                let bridge = try promptBuilder(a)
                // The sheet's Engine Chat…: the sheet closes and the prompt dock opens for its node.
                try did(bridge.perform(.engineChat), "Engine Chat… is the sheet's.")
                return try await promptBuilderSettled()
            },
            "promptBuilder.preview": { a in
                let bridge = try promptBuilder(a)
                let id = a["id"].string ?? ""
                switch a["action"].string ?? "" {
                // Preview: drawn on the first GPU server (paid). It refuses without a server or a prompt.
                case "start": try did(bridge.perform(.preview), "Nothing to draw: a video model, no prompt, or a preview running.")
                case "stop": try did(bridge.perform(.stopPreview), "No preview is running.")
                case "show": try did(bridge.perform(.showShot(id)), "No preview \(id).")
                case "compare": try did(bridge.perform(.compare), "Compare needs a preview before the one shown.")
                case "done": try did(bridge.perform(.endCompare), "Nothing is compared.")
                case "restore": try did(bridge.perform(.useShot(id)), "No preview \(id).")
                case "copyPrompt": try did(bridge.perform(.copyShotPrompt(id)), "No preview \(id).")
                case "delete": try did(bridge.perform(.deleteShot(id)), "No preview \(id).")
                default: throw AutomationError("invalid_argument", "action is start, stop, show, compare, done, restore, copyPrompt or delete.")
                }
                return try await promptBuilderSettled()
            },
            "promptBuilder.close": { a in
                let bridge = try promptBuilder(a)
                // The sheet's Cancel, or the window's close button.
                try did(bridge.perform(.close), "The window is not open.")
                return try await promptBuilderSettled()
            },
        ]
    }

    /// The builder `builder` names, or the sheet when it is up, else the window; it must be open.
    private static func promptBuilder(_ a: AutomationValue) throws -> PromptBuilderBridge {
        _ = try ready()
        let sheet = PromptBuilderBridge.sheet, window = PromptBuilderBridge.window
        let bridge: PromptBuilderBridge?
        switch a["builder"].string {
        case "sheet": bridge = sheet
        case "window": bridge = window
        case nil: bridge = sheet?.isOpen == true ? sheet : window
        default: throw AutomationError("invalid_argument", "builder is window or sheet.")
        }
        guard let bridge, bridge.isOpen else {
            throw AutomationError("invalid_state", "The Prompt Builder is not open (promptBuilder.open).")
        }
        return bridge
    }

    private static func promptBuilderSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        // The fields' writes come back from the window's tree as posted messages: wait until both builders' forms and
        // drafts agree (2 s at most) instead of trusting the fixed time above on a busy machine.
        let end = Date().addingTimeInterval(2)
        while !(PromptBuilderBridge.window?.settled ?? true && PromptBuilderBridge.sheet?.settled ?? true), Date() < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try promptBuilderInspect()
    }

    static func promptBuilderInspect() throws -> AutomationValue {
        _ = try ready()
        func describe(_ bridge: PromptBuilderBridge?) -> AutomationValue {
            guard let bridge else { return .null }
            let d = bridge.draft, f = bridge.store.form, lists = bridge.store.lists
            var traits: [String: AutomationValue] = [:]
            for (k, v) in d.traits { traits[k] = .array(v.map(AutomationValue.string)) }
            var picks: [String: AutomationValue] = [:]
            for (k, v) in d.picks { picks[k] = .array(v.map(AutomationValue.string)) }
            let groups: [AutomationValue] = lists.ids("groups").compactMap { id in
                guard let e: TraitEntryItem = lists.item(id) else { return nil }
                return ["id": .string(String(id.split(separator: ":")[1])), "title": .string(e.title),
                        "chips": .array(e.chipRows.joined().map { .string(String($0.dropFirst(7))) })]
            }
            return [
                "shown": .bool(bridge.inSheet ? f.sheetShown : bridge.windowShown),
                "open": .bool(bridge.isOpen),
                "node": bridge.target.map { .string($0.id) } ?? .null,
                "model": .string(d.model.rawValue), "modelTitle": .string(d.model.title), "locked": .bool(f.lockedModel),
                "models": .array(f.modelChoices.map { .string($0.id) }),
                "character": d.characterID.map { .string($0.uuidString) } ?? .null,
                "isPerson": .bool(d.isPerson), "gender": .string(d.gender), "age": .number(Double(d.age)),
                "subject": .string(d.subject), "action": .string(d.action), "place": .string(d.place), "text": .string(d.text),
                "triggerWords": .string(d.triggerWords), "avoid": .string(d.avoid),
                "traits": .object(traits), "picks": .object(picks), "lookOpen": .bool(f.lookOpen), "adult": .bool(lists.form.adult),
                "groups": .array(groups),
                "loras": .array(d.loras.map { ["id": .string($0.id), "strength": .number($0.strength)] }),
                "canAddLoRA": .bool(f.canAddLoRA), "lorasShown": .bool(f.lorasShown),
                "prompt": .string(f.prompt), "negative": .string(f.negative), "problem": .string(f.problem),
                "canUse": .bool(f.canUse), "copied": .string(f.copied), "tokens": .string(f.tokensLine),
                "preview": [
                    "canDraw": .bool(f.canDraw), "canPreview": .bool(f.canPreview), "running": .bool(f.running),
                    "status": .string(f.statusLine), "error": .string(f.previewError), "aspect": .string(d.aspect.rawValue),
                    "seed": .number(Double(d.seed)), "keepSeed": .bool(d.keepSeed), "fast": .bool(d.fast), "fastShown": .bool(f.fastShown),
                    "fineTune": .string(d.variant), "comparing": .bool(f.comparing), "changes": .string(f.changesLine),
                    "shots": .array(bridge.shots.map { ["id": .string($0.id.uuidString), "model": .string($0.model.rawValue),
                                                        "seed": .number(Double($0.seed))] }),
                ],
            ]
        }
        return ["window": describe(PromptBuilderBridge.window), "sheet": describe(PromptBuilderBridge.sheet)]
    }
}
