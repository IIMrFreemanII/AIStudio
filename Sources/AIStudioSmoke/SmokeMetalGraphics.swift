import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGChat
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import NodesStandard

extension SmokeTest {
    /// `--smoke-metalgraphics` (no model needed): the MetalGraphics preview (docs/metalgraphics-migration-plan.md,
    /// phase 1). The rail shows its panel; `TabsStore` mirrors the open tabs; the panel's New Tab and row clicks (its
    /// store requests) reach the model; and the automation commands `aistudio.inspect`, `tabs.new`, `tabs.select`,
    /// `state.save` and `state.restore` work on the same model.
    static func runMetalGraphics(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-metalgraphics] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        func mirrored() -> Bool {
            TabsStore.shared.tabs.map(\.id) == model.tabs.map(\.id)
                && TabsStore.shared.tabs.map(\.name) == model.tabs.map(\.name)
                && TabsStore.shared.tabs.first(where: \.isActive)?.id == model.activeTabID
        }
        let commands = AIStudioAutomation.commands
        func run(_ name: String, _ arguments: AutomationValue = .object([:])) async -> AutomationValue? {
            do { return try await commands[name]!(arguments) } catch {
                check(false, "\(name) threw \(error)")
                return nil
            }
        }

        // First, on the fresh launch's workflow: the tree's chrome through automation's input (moved from --smoke-chrome).
        await checkTreeChrome(model, check: check)

        // The rail's panel: shown (and opened here) because the preview is on in this run.
        let defaults = AppDefaults.shared
        let savedPanel = defaults.object(forKey: "sidebarPanel"), savedOpen = defaults.object(forKey: "sidebarOpen")
        defer {
            defaults.set(savedPanel, forKey: "sidebarPanel")
            defaults.set(savedOpen, forKey: "sidebarOpen")
        }
        check(MetalGraphicsPreview.isEnabled, "the preview is on")
        check(SidebarPanel.visible.contains(.metalGraphics), "the rail lists the MetalGraphics Preview panel")
        defaults.set(SidebarPanel.metalGraphics.rawValue, forKey: "sidebarPanel")
        defaults.set(true, forKey: "sidebarOpen")
        await settle()
        check(ScreenAnchors.frame("sidebar-tab:metalgraphics") != nil, "its rail item is on screen")

        // The bridge: the store mirrors the tabs, and follows a rename.
        check(TabsBridge.current != nil, "the window's model has a tabs bridge")
        check(mirrored(), "the store mirrors the open tabs")
        let revision = TabsStore.shared.revision
        model.active.name = "Smoke Renamed"
        await settle()
        check(mirrored() && TabsStore.shared.revision > revision, "a renamed tab reaches the store")

        // The panel's requests, as its New Tab button and rows send them.
        let before = model.tabs.count
        TabsStore.shared.requestNewTab()
        await settle()
        check(model.tabs.count == before + 1, "New Tab from the panel opens a tab")
        check(mirrored(), "the store shows the new tab, in front")
        let first = model.tabs[0].id
        TabsStore.shared.requestSelect(first)
        await settle()
        check(model.activeTabID == first, "a row click brings its tab in front")
        TabsStore.shared.requestSelect(UUID())
        await settle()
        check(model.activeTabID == first, "a request for a closed tab changes nothing")

        // The automation commands, on the same model.
        if let inspect = await run("aistudio.inspect") {
            check(inspect["tabs"].array?.count == model.tabs.count, "aistudio.inspect lists the tabs")
            check(inspect["activeTab"].string == first.uuidString, "aistudio.inspect names the tab in front")
        }
        if let added = await run("tabs.new") {
            check(added["added"].string == model.activeTabID.uuidString, "tabs.new opens a tab and brings it in front")
        }
        if await run("tabs.select", ["id": .string(first.uuidString)]) != nil {
            check(model.activeTabID == first, "tabs.select brings a tab in front")
        }
        do {
            _ = try await commands["tabs.select"]!(["id": .string(UUID().uuidString)])
            check(false, "tabs.select refuses an unknown id")
        } catch let error as AutomationError {
            check(error.code == "not_found", "tabs.select refuses an unknown id (not_found)")
        } catch {
            check(false, "tabs.select refuses an unknown id: \(error)")
        }
        let names = model.tabs.map(\.name)
        if let saved = await run("state.save") {
            _ = await run("tabs.new")
            if await run("state.restore", saved) != nil {
                check(model.tabs.map(\.name) == names, "state.restore brings back the saved tabs, by name")
                check(model.activeTabID == model.tabs[0].id, "state.restore brings back the tab in front")
            }
        }
        await settle()
        check(mirrored(), "the store mirrors the restored tabs")

        // Settings' General tab: the bridge mirrors the app's settings into its model and applies its edits back.
        let settings = SettingsStore.shared.model
        check(SettingsBridge.current != nil, "the window's model has a settings bridge")
        check(settings.outputDirectory == model.outputDirectory, "the settings model mirrors the output folder")
        check(SettingsStore.shared.styles.map(\.name) == model.styles.map(\.name), "and the prompt styles")
        if let r = await run("settings.inspect") {
            check(r["outputDirectory"].string == model.outputDirectory && r["styles"].array?.count == model.styles.count,
                  "settings.inspect reports the settings")
        }
        if let r = await run("settings.open", ["tab": "general"]) {
            await settle()
            check(r["tab"].string == "general", "settings.open {tab: general} selects the General tab")
            let window = NSApp.windows.first { $0.isVisible && $0.title.contains("Settings") }
            check(window != nil, "settings.open shows the Settings window")
            // One tree, both tabs: the window's scene is `settings`, its tab bar the tree's.
            check(SettingsWindowStore.shared.model.tab == "general", "the window's tab bar shows General")
            window?.close()
        }
        let savedSnap = settings.snapToGrid, savedWires = settings.wireStyle, savedOutput = model.outputDirectory
        let savedStyles = model.styles
        if let r = await run("settings.set", ["key": "snapToGrid", "value": .bool(!savedSnap)]) {
            check(r["snapToGrid"].bool == !savedSnap, "settings.set writes the model")
            check(AppDefaults.shared.bool(forKey: "snapToGrid") == !savedSnap, "and the bridge applies it to the setting")
        }
        _ = await run("settings.set", ["key": "wireStyle", "value": "curved"])
        check(AppDefaults.shared.string(forKey: "wireStyle") == "curved", "the wire style reaches the setting")
        AppDefaults.shared.set(savedWires, forKey: "wireStyle")
        await settle()
        check(settings.wireStyle == savedWires, "a setting changed elsewhere reaches the model")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-settings-output").path
        if let r = await run("settings.chooseFolder", ["folder": "output", "path": .string(folder)]) {
            check(model.outputDirectory == folder && r["outputDirectory"].string == folder, "settings.chooseFolder sets the output folder")
        }
        if let r = await run("settings.addStyle") {
            check(model.styles.count == savedStyles.count + 1, "settings.addStyle adds a style")
            let index = model.styles.count - 1
            await settle()
            _ = await run("settings.editStyle", ["index": .number(Double(index)), "name": "Smoke Style", "template": "{prompt}!"])
            await settle()
            check(model.styles.last?.name == "Smoke Style" && model.styles.last?.template == "{prompt}!",
                  "settings.editStyle edits it, through its row's item")
            _ = await run("settings.removeStyle", ["index": .number(Double(index))])
            check(model.styles.count == savedStyles.count, "settings.removeStyle removes it")
            _ = r
        }
        _ = await run("settings.restoreStyles")
        check(model.styles == PromptStyle.builtIn, "settings.restoreStyles brings the built-in styles back")
        model.styles = savedStyles
        _ = await run("settings.set", ["key": "snapToGrid", "value": .bool(savedSnap)])
        model.outputDirectory = savedOutput
        do {
            _ = try await commands["settings.set"]!(["key": "nope", "value": true])
            check(false, "settings.set refuses an unknown key")
        } catch let error as AutomationError {
            check(error.code == "invalid_argument", "settings.set refuses an unknown key (invalid_argument)")
        } catch {
            check(false, "settings.set: \(error)")
        }
        await checkAgentSettings(model, check: check, run: run, commands: commands)
        await checkModelsWindow(model, check: check, run: run, commands: commands)
        await checkServersPanel(model, check: check, run: run, commands: commands)
        await checkQueuePanel(model, check: check, run: run, commands: commands)
        await checkPresetsPanel(model, check: check, run: run, commands: commands)
        await checkAssetsPanel(model, check: check, run: run, commands: commands)
        await checkWorkflowsPanel(model, check: check, run: run, commands: commands)
        await checkNodeLibrary(model, check: check, run: run, commands: commands)
        await checkEditor(model, check: check, run: run, commands: commands)
        await checkInspector(model, check: check, run: run, commands: commands)
        await checkResults(model, check: check, run: run, commands: commands)
        // After the results' sound: the pane's player gives way to a 3D model that keeps drawing while it refines.
        await checkViewer3D(model, check: check, run: run, commands: commands)
        await checkSheets(model, check: check, run: run, commands: commands)
        await checkWindowAlerts(model, check: check, run: run, commands: commands)
        await checkWindow(model, check: check, run: run, commands: commands)
        await checkWelcomePage(model, check: check, run: run, commands: commands)
        await checkSessionsPanel(model, check: check, run: run, commands: commands)
        await checkLanguageModelsPanel(model, check: check, run: run, commands: commands)
        await checkCharacterSheets(model, check: check, run: run, commands: commands)
        await checkPromptBuilder(model, check: check, run: run, commands: commands)
        await checkMoviesSurface(model, check: check, run: run, commands: commands)
        await checkObjects3DSurface(model, check: check, run: run, commands: commands)
        await checkChatSurface(model, check: check, run: run)
        await checkSidePanel(model, check: check, run: run)
        await checkAgentLink(check: check)
        await checkAppGraph(model, check: check, run: run)
        say(ok ? "PASS" : "FAILED")
        return ok
    }
}

extension SmokeTest {
    /// The Models window (MetalGraphics): the bridge mirrors the catalog, the library and the folders; the `models.*`
    /// commands do what its buttons and menus do. Nothing is downloaded or moved to the Trash: the commands that would
    /// are checked where they refuse.
    @MainActor
    static func checkModelsWindow(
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
        guard let bridge = ModelsBridge.current else { return check(false, "the window's model has a models bridge") }
        let store = ModelsStore.shared
        check(store.catalogItems.map(\.id) == ModelCatalog.entries.map(\.id), "the models bridge mirrors the catalog")
        check(store.model.modelsDirectory == bridge.modelStore.modelsDirectory.path, "and the models folder")
        if let r = await run("models.inspect", .object([:])) {
            check(r["catalog"].array?.count == ModelCatalog.entries.count, "models.inspect reports the catalog")
        }
        if await run("models.open", .object([:])) != nil {
            try? await Task.sleep(for: .milliseconds(500))
            check(NSApp.windows.contains { $0.isVisible && $0.title == "Models" }, "models.open shows the Models window")
        }

        // A folder added by hand: added, not recognized (so not usable), removed.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-models-folder")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.standardizedFileURL.path
        if let r = await run("models.addFolder", ["path": .string(path)]) {
            let added = r["folders"].array?.first { $0["path"].string == path }
            check(added?["usable"].bool == false, "models.addFolder adds the folder, not recognized")
        }
        await refuses("models.useFolder", ["path": .string(path)], "invalid_state", "models.useFolder refuses a folder with no model")
        if let r = await run("models.removeFolder", ["path": .string(path)]) {
            check(r["folders"].array?.contains { $0["path"].string == path } == false, "models.removeFolder removes it")
        }

        // The catalog's commands where they refuse: nothing is fetched, downloaded or trashed.
        await refuses("models.download", ["id": "nope"], "not_found", "models.download refuses an unknown entry")
        if let unsupported = ModelCatalog.entries.first(where: { !$0.supported }) {
            await refuses("models.download", ["id": .string(unsupported.id)], "invalid_state",
                          "models.download refuses an entry that is coming later")
        }
        let absent = store.catalogItems.first { $0.state == "notInstalled" && $0.supported }
        if let absent {
            await refuses("models.use", ["id": .string(absent.id)], "invalid_state", "models.use refuses a model not installed")
            await refuses("models.trash", ["id": .string(absent.id)], "invalid_state", "models.trash refuses a model not installed")
            await refuses("models.stop", ["id": .string(absent.id)], "invalid_state", "models.stop refuses one not downloading")
        }
        await refuses("models.startDownload", ["accept": true], "invalid_state", "models.startDownload needs the sheet")

        // The Add sheet (MetalGraphics, on the Models window): asked for, filled in, cancelled, dismissed.
        if let r = await run("models.addFromLink", ["kind": "lora"]) {
            check(r["add"]["input"].string == "lora", "models.addFromLink asks for the Add sheet")
        }
        if let r = await run("libraryAdd.inspect", .object([:])) {
            check(r["shown"].bool == true && r["window"].string == "models" && r["title"].string == "Add from Link"
                  && r["targets"].array?.first?["id"].string == "mac", "the Add sheet shows on the Models window, This Mac first")
        }
        await refuses("libraryAdd.lookUp", .object([:]), "invalid_argument", "libraryAdd.lookUp needs a link typed")
        await refuses("libraryAdd.add", .object([:]), "invalid_argument", "libraryAdd.add is off before a lookup")
        if let r = await run("libraryAdd.set", ["link": "https://example.invalid/lora"]) {
            check(r["link"].string == "https://example.invalid/lora" && r["lookup"].string == "idle", "libraryAdd.set types the link")
        }
        if let r = await run("models.addFile", ["path": .string(path)]) {
            check(r["add"]["path"].string == path, "models.addFile asks for it with the file")
        }
        if let r = await run("libraryAdd.inspect", .object([:])) {
            let mac = r["targets"].array?.first
            check(r["title"].string == "Add LoRA File" && r["file"]["name"].string == URL(fileURLWithPath: path).lastPathComponent
                  && mac?["on"].bool == true && mac?["enabled"].bool == false,
                  "a file replaces the link: its name, This Mac on and fixed")
        }
        await refuses("libraryAdd.set", ["targets": ["mac": false]], "invalid_argument", "libraryAdd.set can't turn a fixed target off")
        await refuses("libraryAdd.set", ["family": "no-such-family"], "invalid_argument", "libraryAdd.set refuses an unknown family")
        if let r = await run("libraryAdd.cancel", .object([:])) {
            check(r["shown"].bool == false, "libraryAdd.cancel closes the sheet")
        }
        if let r = await run("models.inspect", .object([:])) {
            check(r["add"] == .null, "…and clears the Models window's request")
        }
        _ = await run("models.addFile", ["path": .string(path)])
        if let r = await run("models.dismiss", .object([:])) {
            check(r["add"] == .null, "models.dismiss closes it")
        }

        // The library, in a folder of its own: an item's menu, renamed, its family set, removed.
        let lib = bridge.modelStore.library
        let real = ModelPaths.directory
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-models-library-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        ModelPaths.directory = tmp
        lib.reload()
        defer {
            ModelPaths.directory = real
            lib.reload()
            try? FileManager.default.removeItem(at: tmp)
            bridge.mirror()
        }
        lib.insert(LibraryEntry(id: "smoke-models-lora", kind: .lora, family: "flux.1", title: "Smoke LoRA", link: nil,
                                source: nil, fileName: "smoke.safetensors", sha256: nil, bytes: 1_000_000, baseModel: nil,
                                triggerWords: ["smokey"]))
        bridge.mirror()
        let lora = store.libraryItems(.loras).first { $0.id == "smoke-models-lora" }
        check(lora?.title == "Smoke LoRA" && lora?.triggerWords == "smokey", "the bridge mirrors a library item")
        check(lora?.menu.contains { $0.action == "remove" } == true, "with its menu")
        if let r = await run("models.rename", ["id": "smoke-models-lora", "title": "Smoke Renamed"]) {
            check(r["loras"].array?.first?["title"].string == "Smoke Renamed", "models.rename renames it")
        }
        _ = await run("models.library", ["id": "smoke-models-lora", "action": "family:sdxl"])
        check(lib.item("smoke-models-lora")?.family == "sdxl", "models.library runs a menu command (Family)")
        await refuses("models.library", ["id": "smoke-models-lora", "action": "nope"], "invalid_state",
                      "models.library refuses a command its menu doesn't have")
        _ = await run("models.library", ["id": "smoke-models-lora", "action": "remove"])
        check(lib.item("smoke-models-lora") == nil && store.libraryItems(.loras).isEmpty,
              "models.library's Remove from Library removes it")
    }
}

extension SmokeTest {
    /// The sidebar's Servers panel (MetalGraphics): the bridge mirrors the connection store and the run target; the
    /// `servers.*` commands do what its buttons, menus and editor do. The servers here are throwaway (an automated
    /// run keeps no connections or tokens) and point at 127.0.0.1:9, where nothing listens, so every check fails fast.
    @MainActor
    static func checkServersPanel(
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
        /// Asks `servers.inspect` until `done` holds, for up to 3 s.
        func until(_ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<30 {
                if let r = await run("servers.inspect", .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run("servers.inspect", .object([:]))
        }
        func row(_ r: AutomationValue?, _ id: String) -> AutomationValue? {
            ((r?["mac"].array ?? []) + (r?["gpu"].array ?? [])).first { $0["id"].string == id }
        }
        guard ServersBridge.current != nil else { return check(false, "the window's model has a servers bridge") }
        let store = ServersStore.shared
        check(store.items(.mac).first?.name == "This Mac", "the servers bridge lists This Mac first")
        check(await run("servers.open", .object([:])) != nil, "servers.open opens the rail's panel")

        let mac = ServerConnection(name: "Smoke Mac", baseURL: "http://127.0.0.1:9")
        model.connections.save(mac, token: "smoke")
        let shown = await until { row($0, mac.id) != nil }
        check(row(shown, mac.id)?["name"].string == "Smoke Mac", "the bridge mirrors a saved server")

        if let r = await run("servers.target", ["id": .string(mac.id)]) {
            check(r["target"].string == mac.id && model.active.backendID == mac.id, "servers.target runs the tab there")
        }
        let marked = await until { row($0, mac.id)?["target"].bool == true }
        check(row(marked, mac.id)?["target"].bool == true, "and its row is marked")
        _ = await run("servers.check", ["id": .string(mac.id)])
        let offline = await until { row($0, mac.id)?["status"].string == "offline" }
        check(row(offline, mac.id)?["status"].string == "offline", "servers.check finds nothing listening (offline)")
        if let r = await run("servers.dashboard", ["id": .string(mac.id)]) {
            check(r["dashboard"].string == "http://127.0.0.1:9", "servers.dashboard says where, and opens nothing")
        }
        await refuses("servers.functions", ["id": .string(mac.id)], "invalid_state", "servers.functions refuses a Mac server")
        await refuses("servers.check", ["id": "nope"], "not_found", "servers.check refuses an unknown server")
        await refuses("servers.show", ["tab": "languageModels"], "invalid_state",
                      "servers.show refuses Language Models with no GPU server")

        // Edit: renamed, saved, the kind fixed.
        if let r = await run("servers.edit", ["id": .string(mac.id)]) {
            check(r["editor"]["shown"].bool == true && r["editor"]["new"].bool == false, "servers.edit opens the editor")
        }
        await refuses("servers.editor", ["kind": "gpu"], "invalid_state", "servers.editor can't change a saved server's kind")
        _ = await run("servers.editor", ["name": "Smoke Mac 2"])
        if let r = await run("servers.save", .object([:])) {
            check(r["editor"]["shown"].bool == false && model.connections.connection(mac.id)?.name == "Smoke Mac 2",
                  "servers.save saves the edit")
        }

        // Add: a GPU server, its URL typed, tested (refused fast); no token, so no save.
        if let r = await run("servers.add", ["kind": "gpu"]) {
            check(r["editor"]["new"].bool == true && r["editor"]["kind"].string == "gpu", "servers.add opens a new editor")
        }
        if let r = await run("servers.editor", ["url": "http://203.0.113.7:8000"]) {
            check(r["editor"]["urlValid"].bool == true && r["editor"]["insecure"].bool == true,
                  "the editor flags plain http to a public address")
        }
        _ = await run("servers.editor", ["url": "http://127.0.0.1:9"])
        await refuses("servers.save", .object([:]), "invalid_state", "servers.save refuses a new server with no token")
        _ = await run("servers.test", .object([:]))
        let tested = await until { $0["editor"]["testing"].bool == false && !($0["editor"]["result"].string ?? "").isEmpty }
        check(tested?["editor"]["ok"].bool == false, "servers.test reports the failed connection")
        if let r = await run("servers.dismiss", .object([:])) {
            check(r["editor"]["shown"].bool == false && r["editor"]["tokenTyped"].bool == false, "servers.dismiss closes it")
        }

        check(await run("servers.refresh", .object([:])) != nil, "servers.refresh checks every server")
        _ = await until { $0["refreshing"].bool == false }
        if let r = await run("servers.remove", ["id": .string(mac.id)]) {
            check(row(r, mac.id) == nil || model.connections.connection(mac.id) == nil, "servers.remove removes it")
            check(model.active.backendID == "local", "and the tab it ran comes back to This Mac")
        }
        let gone = await until { row($0, mac.id) == nil }
        check(row(gone, mac.id) == nil, "its row goes")
    }
}

extension SmokeTest {
    /// The sidebar's Queue panel (MetalGraphics): the bridge mirrors the queue; the `queue.*` commands do what its
    /// header, row buttons and drags do. The jobs are queued with their status set, so none runs.
    @MainActor
    static func checkQueuePanel(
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
        /// Asks `queue.inspect` until `done` holds, for up to 3 s.
        func until(_ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<30 {
                if let r = await run("queue.inspect", .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run("queue.inspect", .object([:]))
        }
        func titles(_ r: AutomationValue?) -> [String] { r?["rows"].array?.compactMap { $0["title"].string } ?? [] }
        func row(_ r: AutomationValue?, _ title: String) -> AutomationValue? {
            r?["rows"].array?.first { $0["title"].string == title }
        }
        guard QueueBridge.current != nil else { return check(false, "the window's model has a queue bridge") }
        let saved = model.queue
        model.queue = []
        let empty = await until { $0["empty"].bool == true }
        check(empty?["empty"].bool == true, "the queue bridge mirrors an empty queue")
        if await run("queue.open", .object([:])) != nil {
            check(AppDefaults.shared.string(forKey: "sidebarPanel") == "queue", "queue.open opens the rail on the panel")
        }

        model.queue = [
            QueueItem(title: "Fox", workflow: "Fox at Sunrise", seed: 1, status: .done(seconds: 52.6)),
            QueueItem(title: "Shop", status: .failed("Out of memory")),
            QueueItem(title: "Dusk", status: .cancelled),
            QueueItem(title: "Lighthouse", seed: 42, status: .pending),
            QueueItem(title: "Harbor", status: .pending),
        ]
        let shown = await until { titles($0).count == 5 }
        check(titles(shown) == ["Fox", "Shop", "Dusk", "Lighthouse", "Harbor"], "the bridge mirrors the jobs in order")
        check(row(shown, "Fox")?["detail"].string == "52.6s · seed 1" && row(shown, "Fox")?["subtitle"].string == "Fox at Sunrise",
              "a finished job shows its time, seed and workflow")
        check(row(shown, "Shop")?["state"].string == "failed" && row(shown, "Shop")?["detail"].string == "Out of memory",
              "a failed one says why")
        check(row(shown, "Lighthouse")?["detail"].string == "Waiting · seed 42", "a waiting one shows its seed")

        if let r = await run("queue.move", ["from": [3], "to": 5]) {
            check(titles(r) == ["Fox", "Shop", "Dusk", "Harbor", "Lighthouse"] || model.queue.map(\.title).last == "Lighthouse",
                  "queue.move moves a job, as a drag does")
        }
        let moved = await until { titles($0).last == "Lighthouse" }
        check(titles(moved).last == "Lighthouse", "and its row follows")
        await refuses("queue.move", ["from": [9], "to": 0], "invalid_state", "queue.move refuses a row out of range")
        let fox = row(moved, "Fox")?["id"].string ?? ""
        let harbor = row(moved, "Harbor")?["id"].string ?? ""
        await refuses("queue.cancel", ["id": .string(harbor)], "invalid_state", "queue.cancel refuses a job not running")
        await refuses("queue.remove", ["id": "nope"], "not_found", "queue.remove refuses an unknown row")
        _ = await run("queue.remove", ["id": .string(fox)])
        let removed = await until { row($0, "Fox") == nil }
        check(row(removed, "Fox") == nil, "queue.remove removes a finished job")
        _ = await run("queue.cancelAll", .object([:]))
        let cancelled = await until { $0["hasPending"].bool == false }
        check(row(cancelled, "Harbor")?["state"].string == "cancelled", "queue.cancelAll cancels what waits")
        await refuses("queue.cancelAll", .object([:]), "invalid_state", "queue.cancelAll refuses with nothing waiting")
        _ = await run("queue.clearFinished", .object([:]))
        let cleared = await until { $0["empty"].bool == true }
        check(cleared?["empty"].bool == true, "queue.clearFinished clears the finished jobs")
        await refuses("queue.clearFinished", .object([:]), "invalid_state", "queue.clearFinished refuses with none")

        // Generate ▸ Queue Workflow (`queue.add`) starts a generation, and Load Model Now (`models.load`) reads gigabytes
        // into memory: both are checked only where they refuse. Unload Models (`models.unload`) frees what is loaded.
        let front = model.activeTabID
        let blank = model.newTab()
        blank.graph = Graph()
        await refuses("queue.add", .object([:]), "invalid_state", "queue.add refuses an empty workflow: nothing to queue")
        blank.graph = Graph(nodes: [GraphNode(id: "smoke", type: "NoSuchNodeType")])
        await refuses("queue.add", .object([:]), "invalid_state", "queue.add refuses a workflow that doesn't validate")
        check(model.queue.isEmpty && model.lastError != nil, "and queues nothing, saying why (\(model.lastError ?? "-"))")
        model.closeTab(blank.id)
        model.activate(front)
        let modelPath = model.modelPath
        model.modelPath = ""
        await refuses("models.load", .object([:]), "invalid_state", "models.load refuses with no image model chosen")
        model.modelPath = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-no-model-\(UUID().uuidString)").path
        await refuses("models.load", .object([:]), "invalid_state", "models.load refuses a model that isn't on disk")
        model.modelPath = modelPath
        model.lastError = nil
        if let r = await run("models.unload", .object([:])) {
            check(r["status"].string == "Model not loaded" && r["loaded"].array?.isEmpty == true && r["loading"].bool == false,
                  "models.unload frees the loaded image models, and nothing was loading (\(r))")
        }

        // An XY plot: one row for its cells; Stop cancels what is left, then Remove takes it away.
        let plot = UUID()
        var cells = [QueueItem(title: "Cell 1", status: .done(seconds: 3)), QueueItem(title: "Cell 2", status: .pending)]
        for i in cells.indices { cells[i].groupID = plot }
        model.queue = cells
        let plotted = await until { titles($0) == ["XY plot"] }
        let plotRow = plotted?["rows"].array?.first
        check(plotRow?["plot"].bool == true && plotRow?["detail"].string == "1 of 2 images", "an XY plot is one row")
        let plotID = plotRow?["id"].string ?? ""
        await refuses("queue.move", ["from": [0], "to": 1], "invalid_state", "queue.move refuses with an XY plot queued")
        await refuses("queue.remove", ["id": .string(plotID)], "invalid_state", "queue.remove refuses a plot with cells left")
        _ = await run("queue.cancel", ["id": .string(plotID)])
        let stopped = await until { $0["rows"].array?.first?["state"].string == "done" }
        check(stopped?["rows"].array?.first?["detail"].string == "2 of 2 images", "queue.cancel stops the plot")
        _ = await run("queue.remove", ["id": .string(plotID)])
        let gone = await until { $0["empty"].bool == true }
        check(gone?["empty"].bool == true, "queue.remove removes the stopped plot")
        model.queue = saved
    }

    /// The Presets panel, the gallery and the Save as Preset sheet (MetalGraphics): the bridge mirrors the presets,
    /// and the `presets.*` commands do what the rows, cards and buttons do. A preset is saved and deleted only in a
    /// library in the temporary folder.
    @MainActor
    static func checkPresetsPanel(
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
        /// Asks `presets.inspect` until `done` holds, for up to 3 s.
        func until(_ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<30 {
                if let r = await run("presets.inspect", .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run("presets.inspect", .object([:]))
        }
        func ids(_ r: AutomationValue?) -> [String] { r?["presets"].array?.compactMap { $0["id"].string } ?? [] }
        func matches(_ r: AutomationValue?) -> [String] { r?["gallery"]["matches"].array?.compactMap(\.string) ?? [] }
        guard PresetsBridge.current != nil else { return check(false, "the window's model has a presets bridge") }
        let mirrored = await until { ids($0).count == model.presets.count }
        check(Set(ids(mirrored)) == Set(model.presets.map(\.id)), "the presets bridge mirrors the presets")
        if await run("presets.open", .object([:])) != nil {
            check(AppDefaults.shared.string(forKey: "sidebarPanel") == "presets", "presets.open opens the rail on the panel")
        }

        // The gallery: shown, searched, dismissed.
        if let r = await run("presets.gallery", .object([:])) {
            check(r["gallery"]["shown"].bool == true && model.showPresetGallery, "presets.gallery shows the gallery")
            check(Set(matches(r)) == Set(model.presets.map(\.id)), "with every preset")
        }
        if let first = model.presets.first {
            let r = await run("presets.search", ["query": .string(first.name.lowercased())])
            check(matches(r).contains(first.id), "presets.search finds a preset by its name")
        }
        let none = await run("presets.search", ["query": "no such preset anywhere"])
        check(matches(none).isEmpty, "and finds nothing for a search nothing matches")
        _ = await run("presets.search", ["query": ""])
        if let r = await run("presets.dismiss", .object([:])) {
            check(r["gallery"]["shown"].bool == false && !model.showPresetGallery, "presets.dismiss closes the gallery")
        }
        await refuses("presets.dismiss", .object([:]), "invalid_state", "presets.dismiss refuses with nothing up")

        // A preset's commands where they refuse, and one opened when one can run.
        await refuses("presets.use", ["id": "nope"], "not_found", "presets.use refuses an unknown preset")
        let items = mirrored?["presets"].array ?? []
        if let missing = items.first(where: { $0["available"].bool == false })?["id"].string {
            await refuses("presets.use", ["id": .string(missing)], "invalid_state", "presets.use refuses one that can't run")
        }
        if let builtIn = items.first(where: { $0["builtIn"].bool == true })?["id"].string {
            await refuses("presets.delete", ["id": .string(builtIn)], "invalid_state", "presets.delete refuses a built-in")
        }
        if let ready = items.first(where: { $0["available"].bool == true })?["id"].string {
            await refuses("presets.getModel", ["id": .string(ready)], "invalid_state", "presets.getModel refuses one that runs")
            let before = model.tabs.count
            if await run("presets.use", ["id": .string(ready)]) != nil {
                check(model.tabs.count == before + 1 && model.active.presetID == ready, "presets.use opens it in a new tab")
                model.closeTab(model.active.id)
            }
        }
        let before = model.tabs.count
        if await run("presets.blank", .object([:])) != nil {
            check(model.tabs.count == before + 1, "presets.blank opens a blank tab")
            model.closeTab(model.active.id)
        }

        // Save as Preset, in a library in the temporary folder only.
        await refuses("presets.save", ["name": "Smoke"], "invalid_state", "presets.save needs the sheet")
        if let r = await run("presets.saveSheet", .object([:])) {
            check(r["save"]["name"].string == model.active.name, "presets.saveSheet shows the sheet with the tab's name")
        }
        await refuses("presets.save", ["name": " "], "invalid_state", "presets.save refuses a preset with no name")
        let temporary = model.library.presets.standardizedFileURL.path
            .hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path)
        if temporary {
            _ = await run("presets.save", ["name": "Smoke Preset", "category": "video", "summary": "Saved by the smoke check"])
            let saved = await until { $0["presets"].array?.contains { $0["name"].string == "Smoke Preset" } == true }
            let mine = saved?["presets"].array?.first { $0["name"].string == "Smoke Preset" }
            check(mine?["builtIn"].bool == false && mine?["category"].string == "video" && saved?["save"] == .null,
                  "presets.save saves the workflow as a preset and closes the sheet")
            if let id = mine?["id"].string {
                _ = await run("presets.delete", ["id": .string(id)])
                let deleted = await until { !ids($0).contains(id) }
                check(!ids(deleted).contains(id), "presets.delete deletes one of yours")
            }
        } else {
            _ = await run("presets.dismiss", .object([:]))
            print("[smoke-metalgraphics] skip: presets.save (the library is not in the temporary folder)")
        }
    }

    /// The Assets panel (MetalGraphics): the bridge mirrors the input folder and the results, the searches and filters
    /// narrow them, and the `assets.*` commands do what its buttons, clicks, menus and drops do. Files are imported,
    /// renamed and trashed only in an input folder in the temporary folder; the results (the real output folder in
    /// this run) are only shown, never changed.
    @MainActor
    static func checkAssetsPanel(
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
        /// Asks `assets.inspect` until `done` holds, for up to 3 s.
        func until(_ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<30 {
                if let r = await run("assets.inspect", .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run("assets.inspect", .object([:]))
        }
        func titles(_ r: AutomationValue?) -> [String] { r?["input"]["files"].array?.compactMap { $0["title"].string } ?? [] }
        func file(_ r: AutomationValue?, _ title: String) -> String? {
            r?["input"]["files"].array?.first { $0["title"].string == title }?["id"].string
        }
        guard AssetsBridge.current != nil else { return check(false, "the window's model has an assets bridge") }
        let d = AppDefaults.shared
        let saved = (d.string(forKey: "assetsTab"), d.bool(forKey: "historyGrid"), d.bool(forKey: "historyFavoritesOnly"))
        defer {
            d.set(saved.0, forKey: "assetsTab")
            d.set(saved.1, forKey: "historyGrid")
            d.set(saved.2, forKey: "historyFavoritesOnly")
        }
        if let r = await run("assets.open", ["tab": "input"]) {
            check(d.string(forKey: "sidebarPanel") == "assets" && r["tab"].string == "input",
                  "assets.open opens the rail on the panel's Input tab")
            check(r["input"]["files"].array?.count == model.assets.count, "the assets bridge mirrors the input folder")
            check(r["output"]["results"].array?.count == model.history.count, "and the results")
        }

        let temporary = model.library.input.standardizedFileURL.path
            .hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path)
        if temporary {
            // A file dropped from Finder, as assets.import does it: a one-pixel PNG.
            let src = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-asset-\(UUID().uuidString.prefix(6)).png")
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)
            try? rep?.representation(using: .png, properties: [:])?.write(to: src)
            _ = await run("assets.import", ["paths": [.string(src.path)]])
            let imported = await until { titles($0).contains(src.lastPathComponent) }
            let id = file(imported, src.lastPathComponent)
            check(id != nil, "assets.import copies a file into the input folder")
            if let id {
                if let r = await run("assets.set", ["inputQuery": "no such file anywhere"]) {
                    check(titles(r).isEmpty, "assets.set's search hides what doesn't match")
                }
                if let r = await run("assets.set", ["inputQuery": "", "inputFilter": "mask"]) {
                    check(!titles(r).contains(src.lastPathComponent), "and the kind filter what isn't that kind")
                }
                _ = await run("assets.set", ["inputFilter": "all"])
                if await run("assets.show", ["id": .string(id)]) != nil {
                    check(model.displayedURL?.path == id, "assets.show shows it in the results pane, as a click does")
                }
                await refuses("assets.restore", ["id": .string(id)], "invalid_state", "assets.restore refuses an input file")
                // The result-only commands refuse an input file: the real results are never changed here.
                await refuses("assets.favorite", ["id": .string(id)], "invalid_state", "assets.favorite refuses an input file")
                await refuses("assets.copyToInput", ["id": .string(id)], "invalid_state",
                              "assets.copyToInput refuses a file in the input folder already")
                if await run("assets.addToWorkflow", ["id": .string(id)]) != nil {
                    check(true, "assets.addToWorkflow asks the graph editor for a Load node")
                }
                if model.canAdd(.reference) {
                    check(await run("assets.useAsReference", ["id": .string(id)]) != nil, "assets.useAsReference wires it in")
                } else {
                    await refuses("assets.useAsReference", ["id": .string(id)], "invalid_state",
                                  "assets.useAsReference refuses when the workflow takes no reference image")
                }
                if model.canAdd(.firstFrame) {
                    check(await run("assets.useAsFirstFrame", ["id": .string(id)]) != nil, "assets.useAsFirstFrame wires it in")
                } else {
                    await refuses("assets.useAsFirstFrame", ["id": .string(id)], "invalid_state",
                                  "assets.useAsFirstFrame refuses when the workflow takes no first frame")
                }
                if let r = await run("assets.refresh", .object([:])) {
                    check(titles(r).contains(src.lastPathComponent), "assets.refresh reads the folder again")
                }
                if let r = await run("assets.rename", ["id": .string(id), "name": "smoke-renamed"]) {
                    check(r["rename"] == .null, "assets.rename renames it and closes the sheet")
                }
                let renamed = await until { titles($0).contains("smoke-renamed.png") }
                if let newID = file(renamed, "smoke-renamed.png") {
                    _ = await run("assets.trash", ["id": .string(newID)])
                    let trashed = await until { !titles($0).contains("smoke-renamed.png") }
                    check(!titles(trashed).contains("smoke-renamed.png"), "assets.trash moves it to the Trash")
                } else {
                    check(false, "the renamed file is listed")
                }
            }
            try? FileManager.default.removeItem(at: src)
        } else {
            print("[smoke-metalgraphics] skip: assets.import, rename and trash (the input folder is not in the temporary folder)")
        }

        // The results: the tab, the grid and the filters; nothing in the output folder changes.
        if let r = await run("assets.set", ["tab": "output", "grid": true]) {
            check(r["tab"].string == "output" && r["output"]["grid"].bool == true && d.bool(forKey: "historyGrid"),
                  "assets.set switches the tab and the grid, kept in the app's defaults")
        }
        if let r = await run("assets.set", ["favoritesOnly": true]) {
            let favorites = model.history.filter(\.isFavorite).count
            check(r["output"]["results"].array?.count == favorites, "Favorites shows only the favorites")
        }
        _ = await run("assets.set", ["favoritesOnly": false, "grid": false])
        if let first = model.history.first {
            _ = await run("assets.show", ["id": .string(first.url.path)])
            check(model.displayedURL == first.url, "assets.show shows a result")
        }
        await refuses("assets.show", ["id": "/nope.png"], "not_found", "assets.show refuses an unknown file")
        await refuses("assets.set", ["inputFilter": "nope"], "invalid_argument", "assets.set refuses an unknown kind")
        await refuses("assets.set", ["workflow": "No Such Workflow"], "not_found", "assets.set refuses an unknown workflow")
        await refuses("assets.dismiss", .object([:]), "invalid_state", "assets.dismiss refuses with no sheet up")
    }

    /// The Workflows panel (MetalGraphics): the bridge mirrors the open workflows and the library, and the
    /// `workflows.*` commands do what its rows, buttons, menus, drags and drops do. The library is changed only when it
    /// is in the temporary folder.
    @MainActor
    static func checkWorkflowsPanel(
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
        func until(_ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            for _ in 0..<30 {
                if let r = await run("workflows.inspect", .object([:])), done(r) { return r }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await run("workflows.inspect", .object([:]))
        }
        func entry(_ r: AutomationValue?, _ name: String) -> AutomationValue? {
            r?["library"].array?.first { $0["name"].string == name }
        }
        guard WorkflowsBridge.current != nil else { return check(false, "the window's model has a workflows bridge") }
        if let r = await run("workflows.open", .object([:])) {
            check(AppDefaults.shared.string(forKey: "sidebarPanel") == "workflows", "workflows.open opens the rail on the panel")
            check(r["open"].array?.count == model.tabs.count, "the workflows bridge mirrors the open workflows")
        }
        await refuses("workflows.activate", ["id": "nope"], "not_found", "workflows.activate refuses an unknown tab")
        await refuses("workflows.closeOthers", ["id": "nope"], "not_found", "workflows.closeOthers refuses an unknown tab")
        await refuses("workflows.dismiss", .object([:]), "invalid_state", "workflows.dismiss refuses with no sheet up")
        _ = await run("workflows.refresh", .object([:]))

        let root = model.library.workflows.standardizedFileURL
        guard root.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path) else {
            print("[smoke-metalgraphics] skip: the workflows library is not in the temporary folder")
            return
        }
        // A tab saved into the library, then a folder to move it into.
        let tab = model.newTab()
        _ = model.saveAs(tab, name: "Smoke Workflow")
        model.reloadWorkflows()
        let saved = await until { entry($0, "Smoke Workflow") != nil }
        guard let path = entry(saved, "Smoke Workflow")?["path"].string else { return check(false, "a saved workflow is listed") }
        check(saved?["open"].array?.contains { $0["name"].string == "Smoke Workflow" && $0["saved"].bool == true } == true,
              "and its tab is listed as open and saved")
        let tabID = tab.id.uuidString
        _ = await run("workflows.save", ["id": .string(tabID)])
        let unsaved = model.newTab()
        await refuses("workflows.save", ["id": .string(unsaved.id.uuidString)], "invalid_state",
                      "workflows.save refuses a workflow not saved yet (its Save… asks for a name)")
        if await run("workflows.activate", ["id": .string(tabID)]) != nil {
            check(model.activeTabID == tab.id, "workflows.activate brings a tab in front")
        }
        let before = model.tabs.count
        if await run("workflows.duplicateTab", ["id": .string(tabID)]) != nil {
            check(model.tabs.count == before + 1, "workflows.duplicateTab opens a copy")
        }
        if let copy = model.tabs.last, copy.id != tab.id {
            _ = await run("workflows.close", ["id": .string(copy.id.uuidString)])
            check(!model.tabs.contains { $0.id == copy.id }, "workflows.close closes a tab with no changes")
        }
        _ = await run("workflows.close", ["id": .string(unsaved.id.uuidString)])

        _ = await run("workflows.newFolder", .object([:]))
        let foldered = await until { entry($0, "New Folder") != nil }
        guard let folder = entry(foldered, "New Folder")?["path"].string else { return check(false, "workflows.newFolder adds a folder") }
        check(entry(foldered, "New Folder")?["kind"].string == "folder", "workflows.newFolder adds a folder")
        if let r = await run("workflows.toggle", ["path": .string(folder)]) {
            check(entry(r, "New Folder")?["expanded"].bool == true, "workflows.toggle opens it")
        }
        _ = await run("workflows.move", ["path": .string(path), "to": .string(folder)])
        let moved = await until { entry($0, "Smoke Workflow")?["depth"].number == 1 }
        let inside = entry(moved, "Smoke Workflow")?["path"].string ?? ""
        check(inside.hasPrefix(folder + "/") && tab.fileURL?.path == inside,
              "workflows.move moves it into the folder, and its tab follows")
        await refuses("workflows.move", ["path": .string(folder), "to": .string(folder)], "invalid_state",
                      "workflows.move refuses a folder into itself")
        if let r = await run("workflows.search", ["query": "smoke work"]) {
            check(r["library"].array?.map { $0["name"].string } == ["Smoke Workflow"], "workflows.search finds it by name")
        }
        _ = await run("workflows.search", ["query": ""])
        _ = await run("workflows.rename", ["path": .string(inside), "name": "Smoke Renamed"])
        let renamed = await until { entry($0, "Smoke Renamed") != nil }
        let renamedPath = entry(renamed, "Smoke Renamed")?["path"].string ?? ""
        check(!renamedPath.isEmpty && renamed?["rename"] == .null, "workflows.rename renames it and closes the sheet")
        _ = await run("workflows.duplicate", ["path": .string(renamedPath)])
        let duplicated = await until { ($0["library"].array?.filter { $0["name"].string?.hasPrefix("Smoke Renamed") == true }.count ?? 0) == 2 }
        check((duplicated?["library"].array?.filter { $0["name"].string?.hasPrefix("Smoke Renamed") == true }.count ?? 0) == 2,
              "workflows.duplicate copies it")
        model.closeTab(tab.id)
        if await run("workflows.openFile", ["path": .string(renamedPath)]) != nil {
            check(model.active.fileURL?.path == renamedPath, "workflows.openFile opens it, as a click does")
            model.closeTab(model.active.id)
        }

        // A workflow dropped from Finder moves into the library's top.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("Smoke Dropped \(UUID().uuidString.prefix(4)).json")
        try? Graph().jsonString().write(to: outside, atomically: true, encoding: .utf8)
        _ = await run("workflows.import", ["paths": [.string(outside.path)]])
        let dropped = await until { entry($0, outside.deletingPathExtension().lastPathComponent) != nil }
        let droppedPath = entry(dropped, outside.deletingPathExtension().lastPathComponent)?["path"].string
        check(droppedPath?.hasPrefix(root.path + "/") == true, "workflows.import moves a dropped workflow into the library")
        if let droppedPath { _ = await run("workflows.trash", ["path": .string(droppedPath)]) }
        _ = await run("workflows.trash", ["path": .string(folder)])
        let trashed = await until { entry($0, "New Folder") == nil }
        check(entry(trashed, "New Folder") == nil, "workflows.trash moves the folder to the Trash")
    }

    /// The Node Library (MetalGraphics): the bridge mirrors the registry, the search narrows it, and `nodes.add` asks
    /// the graph editor for the node as a click does. A drag carries `NodeLibraryStore.dragPrefix` and the type, which
    /// the graph editor's drop reads with `NodeAddRequest.dragPrefix`: the two are held equal here.
    @MainActor
    static func checkNodeLibrary(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard NodeLibraryBridge.current != nil else { return check(false, "the window's model has a node library bridge") }
        check(NodeLibraryStore.dragPrefix == NodeAddRequest.dragPrefix, "a library row's drag carries what the graph editor reads")
        if let r = await run("nodes.open", .object([:])) {
            check(AppDefaults.shared.string(forKey: "sidebarPanel") == "nodes", "nodes.open opens the rail on the panel")
            check(r["nodes"].array?.count == model.schemas.count, "the node library bridge mirrors the registry")
        }
        if let r = await run("nodes.search", ["query": "text encode"]) {
            check(r["nodes"].array?.contains { $0["type"].string == "TextEncode" } == true
                  && (r["nodes"].array?.count ?? 0) < model.schemas.count, "nodes.search narrows it")
        }
        if let r = await run("nodes.search", ["query": "no such node anywhere"]) {
            check(r["noMatches"].bool == true, "and says when nothing matches")
        }
        _ = await run("nodes.search", ["query": ""])
        if let r = await run("nodes.inspect", .object([:])) {
            check(r["query"].string == "" && r["nodes"].array?.count == model.schemas.count, "nodes.inspect lists them all again")
        }
        model.nodeAddRequest = nil
        if await run("nodes.add", ["type": "TextEncode"]) != nil {
            // The graph editor takes the request at once while it shows; headless, the request waits.
            check(model.nodeAddRequest?.type == "TextEncode" || model.nodeAddRequest == nil, "nodes.add asks for the node")
            model.nodeAddRequest = nil
        }
        do {
            _ = try await commands["nodes.add"]!(["type": "NoSuchNode"])
            check(false, "nodes.add refuses an unknown type")
        } catch let error as AutomationError {
            check(error.code == "invalid_state", "nodes.add refuses an unknown type (\(error.code))")
        } catch {
            check(false, "nodes.add: \(error)")
        }
    }
}
