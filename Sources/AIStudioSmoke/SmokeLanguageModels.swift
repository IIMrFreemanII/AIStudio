import AIStudioAppCore
import AIStudioLibrary
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MGDesign
import MGSurfaces
import NodesRemote

extension SmokeTest {
    /// `--smoke-metalgraphics`' part (no model needed): the Servers panel is in the window's tree; with a throwaway GPU
    /// server where nothing listens (127.0.0.1:9) its Language Models tab shows the server's error, the Add sheet opens
    /// and its Look Up fails fast, and the commands refuse what they can't do. Nothing is installed or started.
    @MainActor
    static func checkLanguageModelsPanel(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        func refuses(_ name: String, _ arguments: AutomationValue, _ code: String, _ what: String) async {
            do {
                _ = try await commands[name]!(arguments)
                check(false, what)
            } catch let error as AutomationError {
                check(error.code == code, "\(what) (\(code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        func until(_ name: String, _ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<50 {
                if let r = await run(name, .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run(name, .object([:]))
        }
        guard LanguageModelsBridge.current != nil else { return check(false, "the window has a language models bridge") }
        let d = AppDefaults.shared
        let keys = ["sidebarOpen", "sidebarPanel"]
        let saved = keys.map { d.object(forKey: $0) }
        let gpu = ServerConnection(name: "Smoke LLM GPU", kind: .gpu, baseURL: "http://127.0.0.1:9")
        defer {
            if LanguageModelsBridge.current?.shownSheet != nil { LanguageModelsBridge.current?.close() }
            model.connections.remove(gpu.id)
            model.llm.forget(server: gpu.id)
            for (key, value) in zip(keys, saved) { d.set(value, forKey: key) }
        }

        _ = await run("servers.open", .object([:]))
        try? await Task.sleep(for: .milliseconds(200))
        let window = await run("window.inspect", .object([:]))
        check(window?["sidebar"]["panel"].string == "servers",
              "Servers opens in the window's tree, not a native view")
        await refuses("llm.start", ["server": "nope", "model": "nope"], "not_found", "llm.start refuses an unknown model")
        await refuses("llm.settings", ["server": "nope", "model": "nope"], "not_found", "llm.settings refuses an unknown model")
        await refuses("llm.macCopy", ["server": "nope", "model": "nope"], "not_found", "llm.macCopy refuses an unknown model")
        await refuses("llm.remove", ["server": "nope", "model": "nope"], "not_found", "llm.remove refuses an unknown model")
        await refuses("llm.close", .object([:]), "invalid_state", "llm.close refuses with no sheet open")
        await refuses("llm.install", .object([:]), "invalid_state", "llm.install refuses with no sheet open")

        model.connections.save(gpu, token: "smoke")
        let shown = await until("servers.inspect") { ($0["gpu"].array ?? []).contains { $0["id"].string == gpu.id } }
        check(shown != nil, "the GPU server is saved")
        if let r = await run("servers.show", ["tab": "languageModels"]) {
            check(r["tab"].string == "languageModels", "servers.show switches to Language Models")
        }
        await model.llm.refresh(gpu.id)
        let listed = await until("llm.inspect") { ($0["errors"].array ?? []).contains { $0.string?.hasPrefix("Smoke LLM GPU:") == true } }
        check(listed?["tab"].string == "languageModels" && listed?["canAdd"].bool == true,
              "the tab is shown, and a model can be added")
        check((listed?["errors"].array ?? []).contains { $0.string?.hasPrefix("Smoke LLM GPU:") == true },
              "the server that didn't answer says why")
        await checkAnchors(["servers-tabs"], "the tab switch is on screen (the Studio agent's servers-tabs)", check: check)

        guard let opened = await run("llm.add", ["server": .string(gpu.id), "link": "fake/agent"]) else { return }
        check(opened["add"]["link"].string == "fake/agent" && opened["add"]["canInstall"].bool == false,
              "llm.add opens the sheet on the server, the link typed; nothing to install yet")
        let window2 = await run("window.inspect", .object([:]))
        check(window2 != nil && MainWindowStore.shared.model.appSheetShown && MainWindowStore.shared.model.appSheet == "llm-add",
              "the window's tree presents the sheet")
        if let r = await run("llm.lookUp", .object([:])) {
            check(r["add"]["busy"].bool == false && !(r["add"]["error"].string ?? "").isEmpty && r["add"]["found"] == .null,
                  "Look Up on a server that doesn't answer says why")
        }
        await refuses("llm.install", .object([:]), "invalid_state", "llm.install refuses before a Look Up found a model")
        await refuses("llm.add", ["gpu": "H100"], "invalid_argument", "llm.add refuses a GPU with nothing looked up")
        if let r = await run("llm.close", .object([:])) {
            check(r["add"] == .null && !MainWindowStore.shared.model.appSheetShown, "llm.close closes it")
        }
        await refuses("llm.dismissError", ["server": .string(gpu.id), "model": "nope"], "not_found",
                      "llm.dismissError refuses an unknown model")
        _ = await run("servers.show", ["tab": "servers"])
    }

    /// `--smoke-chat`'s part, on the fake GPU server with its fake model installed and warm: the tab lists it, the Add
    /// sheet looks a link up (and installs nothing), the settings sheet loads the model's plan, re-plans for a context
    /// and saves, a click chats with it, Remove… asks first, and Start, Mac copy and Install are checked only where
    /// they refuse. Shut Down GPU stops the fake model.
    @MainActor
    static func checkLanguageModels(_ model: AppModel, key: LLMKey, say: (String) -> Void) async -> Bool {
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say("language models: " + (cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        let commands = AIStudioAutomation.commands
        func run(_ name: String, _ arguments: AutomationValue = .object([:])) async -> AutomationValue? {
            do { return try await commands[name]!(arguments) } catch {
                check(false, "\(name) threw \(error)")
                return nil
            }
        }
        func refuses(_ name: String, _ arguments: AutomationValue, _ code: String, _ what: String) async {
            do {
                _ = try await commands[name]!(arguments)
                check(false, what)
            } catch let error as AutomationError {
                check(error.code == code, "\(what) (\(code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        let server = AutomationValue.string(key.serverID), id = AutomationValue.string(key.modelID)
        func row(_ r: AutomationValue?) -> AutomationValue? {
            r?["models"].array?.first { $0["server"].string == key.serverID && $0["model"].string == key.modelID }
        }
        defer { if LanguageModelsBridge.current?.shownSheet != nil { LanguageModelsBridge.current?.close() } }

        _ = await run("servers.open")
        _ = await run("servers.show", ["tab": "languageModels"])
        var r = await run("llm.inspect")
        check(row(r) != nil && row(r)?["state"].string == "ready", "the tab lists the fake model, ready")
        check(row(r)?["menu"]["power"].string == "Shut Down GPU", "its menu offers Shut Down GPU")

        // Add a Model: looked up on the fake server; nothing is installed.
        r = await run("llm.add", ["server": server, "link": "fake/agent"])
        check(r?["add"]["link"].string == "fake/agent", "llm.add types the link")
        r = await run("llm.lookUp")
        check(r?["add"]["found"]["repo"].string == "fake/agent" && !(r?["add"]["gpus"].array ?? []).isEmpty,
              "Look Up finds the model and the GPUs it fits (\(r?["add"]["error"].string ?? ""))")
        check(r?["add"]["canInstall"].bool == true && r?["add"]["id"].string?.isEmpty == false, "it can be installed, with an id")
        if let context = r?["add"]["contexts"].array?.first?["id"].string, let n = Int(context) {
            r = await run("llm.add", ["context": .number(Double(n))])
            check(r?["add"]["contexts"].array?.first?["checked"].bool == true, "llm.add picks a context")
        }
        await refuses("llm.add", ["quant": "Q9_NOPE"], "invalid_state", "llm.add refuses a quantization the model has none of")
        r = await run("llm.close")
        check(r?["add"] == .null, "Cancel closes it; nothing was installed")
        await refuses("llm.install", .object([:]), "invalid_state", "llm.install refuses once the sheet is closed")

        // The settings sheet: the fake server's plan, a re-plan, Save.
        r = await run("llm.settings", ["server": server, "model": id])
        check(r?["settings"]["loaded"].bool == true && !(r?["settings"]["gpus"].array ?? []).isEmpty,
              "llm.settings loads the model's plan (\(r?["settings"]["error"].string ?? ""))")
        check(r?["settings"]["running"].bool == true, "it says the warm model applies the change after a restart")
        let contexts = r?["settings"]["contexts"].array ?? []
        if let other = contexts.first(where: { $0["checked"].bool != true })?["id"].string, let n = Int(other) {
            r = await run("llm.settings", ["context": .number(Double(n))])
            check(r?["settings"]["replanning"].bool == false
                  && r?["settings"]["contexts"].array?.first { $0["id"].string == other }?["checked"].bool == true,
                  "a new context is re-planned")
        }
        await refuses("llm.settings", ["gpu": "No Such GPU"], "invalid_argument", "llm.settings refuses a GPU the plan lacks")
        r = await run("llm.settings", ["save": true])
        var closed = r?["settings"] == .null
        for _ in 0..<50 where !closed {
            try? await Task.sleep(for: .milliseconds(100))
            closed = (await run("llm.inspect"))?["settings"] == .null
        }
        check(closed, "Save saves and closes the sheet")

        // A click on the row: a chat with it.
        _ = await run("llm.chat", ["server": server, "model": id])
        check(model.activeChat?.transcript.modelID == key.modelID, "llm.chat opens a chat with the model")
        model.activeChatID.map { model.chatsModel.closeChat($0) }

        // Remove… asks first; Start, Mac copy and the failure's × refuse where they can't.
        _ = await run("llm.remove", ["server": server, "model": id])
        let asked = await run("alert.inspect", .object([:]))
        check(asked?["alert"]["title"].string?.hasPrefix("Remove") == true && model.llm.model(key) != nil,
              "Remove… asks first, in the window's alert; nothing is removed yet")
        let cancelled = await run("alert.choose", ["button": "Cancel"])
        check(cancelled?["alert"] == .null && model.llm.model(key) != nil, "the alert's Cancel keeps it")
        await refuses("llm.start", ["server": server, "model": id], "invalid_state", "llm.start refuses a model that runs")
        await refuses("llm.dismissError", ["server": server, "model": id], "invalid_state", "llm.dismissError refuses with no failure")
        await refuses("llm.macCopy", ["server": server, "model": id, "action": "cancel"], "not_found",
                      "llm.macCopy's cancel refuses with no copy")
        if !LocalServer.shared.available {
            await refuses("llm.macCopy", ["server": server, "model": id], "invalid_state",
                          "llm.macCopy refuses while This Mac's server can't run")
        }

        // Shut Down GPU, on the fake model.
        _ = await run("llm.stop", ["server": server, "model": id])
        var stopped = false
        for _ in 0..<100 where !stopped {
            try? await Task.sleep(for: .milliseconds(200))
            stopped = row(await run("llm.inspect"))?["menu"]["power"].string == "Start"
        }
        check(stopped, "llm.stop shuts the fake model down")
        _ = await run("servers.show", ["tab": "servers"])
        return ok
    }
}
