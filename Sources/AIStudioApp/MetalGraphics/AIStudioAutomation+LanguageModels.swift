import AIStudioLibrary
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Servers panel's Language Models tab and its two sheets (docs/Automation.md ▸ Language models), on the paths
/// their controls take. Install, Start, Make Mac Copy and Remove start real work (a download, a GPU, a conversion,
/// a deletion): the checks run them only where they refuse.
extension AIStudioAutomation {
    static var languageModelsCommands: [String: AutomationHost.Command] {
        [
            "llm.inspect": { _ in try llmInspect() },
            "llm.add": { a in
                let bridge = try languageModels()
                // The header's + (or the chat header's Add a Model from a Link…), on the server asked for.
                if bridge.shownSheet != LanguageModelsBridge.addSheet || a["server"].string != nil {
                    if let server = a["server"].string {
                        guard try ready().chatsModel.llm.gpuServers.contains(where: { $0.id == server }) else {
                            throw AutomationError("not_found", "No GPU server \(server) (llm.inspect lists them).")
                        }
                        if bridge.shownSheet == LanguageModelsBridge.addSheet {
                            try did(bridge.perform(.addServer(server)), "The sheet is looking a link up.")
                        } else {
                            try did(bridge.openAdd(serverID: server), "No server to add a model to.")
                        }
                    } else {
                        try did(bridge.perform(.add), "No GPU server to add a model to: add one first (servers.add).")
                    }
                }
                bridge.setAddFields(link: a["link"].string, name: a["name"].string, id: a["id"].string)
                if let path = a["file"].string {
                    try did(bridge.pick(URL(fileURLWithPath: path), projector: false),
                            "A file is chosen only on This Mac's server, while no Look Up runs.")
                    try await lookedUp(bridge)
                }
                if let path = a["projector"].string {
                    try did(bridge.pick(URL(fileURLWithPath: path), projector: true), "Choose the model's file first.")
                    try await lookedUp(bridge)
                }
                if let q = a["quant"].string {
                    try did(bridge.perform(.quant(q)), "No quantization \(q) (llm.inspect's add.quants), or a Look Up runs.")
                    try await lookedUp(bridge)
                }
                if let gpu = a["gpu"].string {
                    guard let i = bridge.addGPUIndex(gpu) else {
                        throw AutomationError("invalid_argument", "No GPU option \(gpu) that fits (llm.inspect's add.gpus).")
                    }
                    try did(bridge.perform(.gpu(i)), "No GPU option \(gpu).")
                }
                if let n = a["context"].number {
                    try did(bridge.perform(.context(Int(n))), "No context of \(Int(n)) tokens (llm.inspect's add.contexts).")
                }
                return try await llmSettled()
            },
            "llm.lookUp": { _ in
                let bridge = try languageModels()
                try did(bridge.perform(.lookUp), "Open the sheet (llm.add) and give it a link first; or a Look Up runs.")
                try await lookedUp(bridge)
                return try await llmSettled()
            },
            "llm.install": { _ in
                let bridge = try languageModels()
                try did(bridge.perform(.install), "Nothing to install: Look Up a model that fits first.")
                return try await llmSettled()
            },
            "llm.settings": { a in
                let bridge = try languageModels()
                if a["model"].string != nil || bridge.shownSheet != LanguageModelsBridge.settingsSheet {
                    let id = try llmRow(a)
                    try did(bridge.perform(.settings(id)), "That model has no settings (Claude's), or an action runs on it.")
                    for _ in 0..<100 where !bridge.settingsLoaded { try await Task.sleep(for: .milliseconds(50)) }
                }
                guard bridge.settingsLoaded, LanguageModelsStore.shared.model.setLoaded else {
                    throw AutomationError("invalid_state", "The model's plan did not come: \(LanguageModelsStore.shared.model.setError)")
                }
                if let n = a["context"].number {
                    try did(bridge.perform(.setContext(Int(n))), "No context of \(Int(n)) tokens (llm.inspect's settings.contexts).")
                    for _ in 0..<100 where bridge.settingsReplanning { try await Task.sleep(for: .milliseconds(50)) }
                }
                if let gpu = a["gpu"].string {
                    guard let i = bridge.settingsGPUIndex(gpu) else {
                        throw AutomationError("invalid_argument", "No GPU option \(gpu) for this context (llm.inspect's settings.gpus).")
                    }
                    try did(bridge.perform(.setGPU(i)), "No GPU option \(gpu).")
                }
                if let f = a["loadFormat"].string {
                    try did(bridge.perform(.loadFormat(f)), "Weight loading is auto, processed or runai, and a GGUF model has none.")
                }
                if let list = a["fallbacks"].array {
                    try did(bridge.setFallbackList(list.compactMap(\.string)), "Each fallback is a GPU label the model fits on.")
                }
                bridge.setSwitches(snapshot: a["snapshot"].bool, mtp: a["mtp"].bool)
                switch a["save"] {
                case .bool(true):
                    try did(bridge.perform(.save(restart: false)), "The sheet can't save now.")
                case .string("restart"):
                    try did(bridge.perform(.save(restart: true)), "Save and Restart is for a running model.")
                default: break
                }
                return try await llmSettled()
            },
            "llm.close": { _ in
                let bridge = try languageModels()
                try did(bridge.shownSheet != nil, "No language-model sheet is open.")
                bridge.perform(.close)
                return try await llmSettled()
            },
            "llm.chat": { a in
                let bridge = try languageModels()
                let id = try llmRow(a)
                try did(bridge.perform(a["new"].bool == true ? .newChat(id) : .chat(id)), "No such model.")
                return try await llmSettled()
            },
            "llm.start": { a in
                let bridge = try languageModels()
                let id = try llmRow(a)
                let row = LanguageModelsStore.shared.item(id)
                try did(row?.subscription == false && row?.powerTitle == "Start" && row?.powerEnabled == true,
                        "Start is not on its menu now (\(row?.subscription == true ? "a subscription model" : row?.powerTitle ?? "")).")
                try did(bridge.perform(.power(id)), "Its server isn't reachable.")
                return try await llmSettled()
            },
            "llm.stop": { a in
                let bridge = try languageModels()
                let id = try llmRow(a)
                let row = LanguageModelsStore.shared.item(id)
                try did(row?.powerTitle == "Shut Down GPU" || row?.powerTitle == "Cancel the Start",
                        "Nothing runs to shut down (\(row?.powerTitle ?? "")).")
                try did(bridge.perform(.power(id)), "Its server isn't reachable.")
                return try await llmSettled()
            },
            "llm.remove": { a in
                let bridge = try languageModels()
                // Remove…: the window asks first; nothing is removed until it is answered.
                try did(bridge.perform(.remove(try llmRow(a))), "It can't be removed now (Claude's, or an action runs on it).")
                return try await llmSettled()
            },
            "llm.macCopy": { a in
                let bridge = try languageModels()
                let action = a["action"].string ?? "start"
                if action == "start" {
                    let id = try llmRow(a)
                    // Make Mac Copy…: the cost sheet comes first; nothing is converted until it is confirmed.
                    try did(bridge.perform(.macCopy(id)),
                            "Make Mac Copy… is for a GPU server's model, while This Mac's server can run and no copy of it runs.")
                } else {
                    let id = try llmRow(a, prefix: "macCopy:")
                    try did(bridge.perform(action == "cancel" ? .cancelCopy(id) : .retryCopy(id)), "No Mac copy of that model.")
                }
                return try await llmSettled()
            },
            "llm.dismissError": { a in
                let bridge = try languageModels()
                try did(bridge.perform(.dismissFailure(try llmRow(a))), "That model shows no failed action.")
                return try await llmSettled()
            },
        ]
    }

    private static func languageModels() throws -> LanguageModelsBridge {
        guard let bridge = LanguageModelsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// A row's id from `server` and `model` (a model's id, as `llm.inspect` lists it).
    private static func llmRow(_ a: AutomationValue, prefix: String = "model:") throws -> String {
        guard let server = a["server"].string, let model = a["model"].string else {
            throw AutomationError("invalid_argument", "This command needs server and model (llm.inspect lists them).")
        }
        let id = prefix + server + "|" + model
        guard LanguageModelsStore.shared.item(id) != nil else {
            throw AutomationError("not_found", "No model \(model) on \(server) (llm.inspect lists them).")
        }
        return id
    }

    private static func lookedUp(_ bridge: LanguageModelsBridge) async throws {
        for _ in 0..<600 where bridge.addLookingUp { try await Task.sleep(for: .milliseconds(50)) }
    }

    private static func llmSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try llmInspect()
    }

    private static func choices(_ list: [LLMChoice]) -> AutomationValue {
        .array(list.map { ["id": .string($0.id), "title": .string($0.title), "checked": .bool($0.checked)] })
    }

    static func llmInspect() throws -> AutomationValue {
        let bridge = try languageModels()
        let store = LanguageModelsStore.shared
        let m = store.model
        var errors: [AutomationValue] = [], installs: [AutomationValue] = [], models: [AutomationValue] = []
        var copies: [AutomationValue] = []
        for i in store.allItems {
            let key = bridge.key(i.id)
            switch i.kind {
            case "error":
                errors.append(.string(i.title))
            case "install":
                installs.append(["id": .string(i.id), "name": .string(i.title), "state": .string(i.detail),
                                 "progress": .number(Double(i.progress)), "error": .string(i.error)])
            case "macCopy":
                copies.append(["server": .string(key?.serverID ?? ""), "model": .string(key?.modelID ?? ""), "name": .string(i.title),
                               "state": .string(i.detail), "failed": .bool(i.failed), "error": .string(i.error)])
            default:
                models.append([
                    "server": .string(key?.serverID ?? ""), "model": .string(key?.modelID ?? ""), "name": .string(i.title),
                    "detail": .string(i.detail), "subscription": .bool(i.subscription), "state": .string(i.chipState),
                    "chip": .string(i.chipLabel), "busy": .string(i.busy), "failure": .string(i.failure),
                    "menu": ["power": .string(i.powerTitle), "powerEnabled": .bool(i.powerEnabled),
                             "settings": .string(i.settingsTitle), "idle": .bool(i.idle),
                             "macCopy": .bool(i.macCopyShown), "macCopyEnabled": .bool(i.macCopyEnabled)],
                ])
            }
        }
        var add: AutomationValue = .null
        if bridge.shownSheet == LanguageModelsBridge.addSheet {
            add = [
                "servers": choices(m.addServers), "server": .string(m.addServerTitle), "local": .bool(m.addLocal),
                "link": .string(m.addLink), "busy": .bool(m.addBusy), "error": .string(m.addError),
                "file": .string(m.addFile), "projector": .string(m.addProjector),
                "found": m.addFound ? ["repo": .string(m.addRepo), "facts": .string(m.addFacts), "parsers": .string(m.addParsers),
                                       "notes": .string(m.addNotes), "noFit": .string(m.addNoFit)] : .null,
                "quants": choices(m.addQuants), "gpus": choices(m.addGPUs), "gpu": .string(m.addGPUTitle),
                "contexts": choices(m.addContexts), "context": .string(m.addContextTitle),
                "name": .string(m.addName), "id": .string(m.addID), "canInstall": .bool(m.addCanInstall),
            ]
        }
        var settings: AutomationValue = .null
        if bridge.shownSheet == LanguageModelsBridge.settingsSheet {
            let key = bridge.settingsModel
            settings = [
                "server": .string(key?.serverID ?? ""), "model": .string(key?.modelID ?? ""), "title": .string(m.setTitle),
                "loaded": .bool(m.setLoaded), "error": .string(m.setError), "busy": .bool(m.setBusy),
                "replanning": .bool(m.setReplanning),
                "contexts": choices(m.setContexts), "context": .string(m.setContextTitle),
                "gpus": choices(m.setGPUs), "gpu": .string(m.setGPUTitle),
                "fallbacks": m.setFallbacks ? .array(store.allFallbacks.map {
                    ["title": .string($0.title), "price": .string($0.price), "warning": .string($0.warning), "note": .string($0.note)]
                }) : .null,
                "fallbackChoices": choices(m.setFallbackChoices),
                "smaller": .string(m.setSmaller), "note": .string(m.setNote), "agents": .string(m.setAgents),
                "loadFormat": .string(m.setLoadFormatTitle), "loadFormatEnabled": .bool(m.setLoadFormatEnabled),
                "snapshot": .bool(m.setSnapshot), "snapshotEnabled": .bool(m.setSnapshotEnabled),
                "mtp": m.setHasMTP ? .bool(m.setMTP) : .null,
                "coldStart": .string(m.setColdStart), "lastStart": .string(m.setLastStart), "running": .bool(m.setRunning),
            ]
        }
        return [
            "tab": .string(ServersStore.shared.model.tab), "canAdd": .bool(m.canAdd), "hint": .bool(m.hint),
            "errors": .array(errors), "installs": .array(installs), "models": .array(models), "macCopies": .array(copies),
            "add": add, "settings": settings,
        ]
    }
}
