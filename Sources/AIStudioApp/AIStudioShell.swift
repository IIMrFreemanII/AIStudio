import Agent
import AIStudioLibrary
import AppKit
import ChatKit
import ClaudeEngine
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat
import MGStudios
import MGSurfaces
import NodesRemote
import NodesStandard

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The app around its windows: MetalGraphics' `RetainedApplication.run` with the four scenes, the menu bar
/// (`AIStudioMenuBar`) and the lifecycle hooks (docs/AppShell.md in MetalGraphics). The executable's `AIStudioMain`
/// calls `run()`.
///
/// In order: `setup` makes the model and every bridge (`Bridges.install`), before the menu bar and the first window;
/// `willFinishLaunching` sets the text defaults; the windows open (restored when the user keeps windows, else the main
/// window; none with `--headless`); `didFinishLaunching` starts automation, the agent link, the local server and the
/// launch hooks; `willTerminate` saves the session and stops what runs beside the app.
///
/// A headless automation session (MCP's `launch` with `mode: "headless"`, and the smoke suite in memory) runs the same
/// scenes through `automation` instead: offscreen Metal, synthetic input, the fake clock, and nothing started beside
/// the app.
@MainActor
package enum AIStudioShell {
    package static let mainSceneID = "main"
    package static let modelsSceneID = "models"
    package static let promptBuilderSceneID = "prompt-builder"
    package static let settingsSceneID = "settings"

    /// Launch-argument hooks from outside this module (the smoke tests), started at did-finish-launching.
    package static var launchHooks: (@MainActor () -> Void)?
    /// The app's model, made in `setup`: what the launch hooks, the smoke runs and the Studio agent drive.
    package private(set) static var model: AppModel?

    /// Runs the app; returns when it quits.
    package static func run() {
        // The UI test fixture is a standalone window with none of the app's state: it takes over before anything loads.
        if CommandLine.arguments.contains("--ui-fixture") { UIFixture.run() }
        // MetalGraphics' MCP `launch` with `mode: "headless"`: the scenes offscreen, served until the session closes.
        if AutomationHost.runHeadlessIfRequested(automation) { return }
        let headless = SmokeTest.headless
        RetainedApplication.run(
            scenes: scenes,
            // `--headless`: no window, no Dock icon, never the focus; the run ends with its own exit.
            launch: headless ? .headless : .standard,
            terminatesAfterLastWindowClosed: !headless,
            willFinishLaunching: { willFinishLaunching() },
            didFinishLaunching: { didFinishLaunching() },
            willTerminate: { willTerminate() },
            setup: { setup() },
            menus: { bar in if let model { AIStudioMenuBar.install(in: bar, model: model) } }
        )
    }

    // MARK: Headless

    /// The app as automation launches it headless: the four scenes, what a launch sets up before the first window
    /// (`configureHeadless`), every command, and the menu bar (so a ⌘ key reaches the same items). An MCP session and
    /// the in-memory smoke suite (`AIStudioAppTests.SmokeTests`) both start from it.
    package static var automation: AutomationApp {
        AutomationApp(scenes: scenes, configure: { _ in configureHeadless() }, commands: AIStudioAutomation.commands,
                      menus: { bar in if let model { AIStudioMenuBar.install(in: bar, model: model) } })
    }

    /// Whether this process serves a headless session: its windows have no AppKit window.
    package private(set) static var isHeadlessSession = false

    /// A headless session's launch, before its first window and again for each new copy in a test: the text defaults,
    /// the model, its bridges and the appearance, as `willFinishLaunching` and `setup` make them. It is an automated
    /// run (`METALGRAPHICS_AUTOMATION_MODE`, which the model, the chats and the servers read): a throwaway library,
    /// chats and server settings, no tokens kept. And it starts nothing a launch starts beside the app: no local
    /// server, no model loaded at launch, no language models' client, no agent link, no launch hooks; MCP servers and
    /// Claude Code start only when a chat asks. The output folder, unless the session's preferences name one, is a
    /// temporary one, so no result lands in the user's.
    static func configureHeadless() {
        isHeadlessSession = true
        setenv("METALGRAPHICS_AUTOMATION_MODE", "headless", 0)
        let defaults = AppDefaults.shared
        let testing = NSClassFromString("XCTestCase") != nil
        if AppDefaults.isIsolated || testing, defaults.string(forKey: "outputDirectory") == nil {
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("AIStudio-output-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            defaults.set(output.path, forKey: "outputDirectory")
        }
        willFinishLaunching()
        setup(migrating: false)
    }

    // MARK: Scenes

    static var scenes: [AppScene] { [main, models, promptBuilder, settings] }

    /// The main window: one tree, its title bar row included (`MainWindow`, kept in step by `MainWindowBridge`).
    static let main = RetainedScene(
        "AIStudio", id: mainSceneID, kind: .single, defaultSize: CGSize(width: 1440, height: 900), chrome: .translucent
    ) { scene in
        SceneWindows.watch(scene) { _, view in
            EditorBridge.canvasView = view
            MainWindowBridge.current?.mirror()
            EditorBridge.current?.mirror()
            InspectorBridge.current?.mirror()
            ResultsBridge.current?.mirror()
        }
        return MainWindow(store: .shared)
    }
    .withMinimumSize(CGSize(width: 1000, height: 640))

    /// The Models window (`ModelsPanel`, kept in step by `ModelsBridge`); its Add from Link and Add File sheet is the
    /// tree's too (`LibraryAddPanel`, kept by `LibraryAddBridge`), shared with the main window.
    static let models = RetainedScene(
        "Models", id: modelsSceneID, kind: .single, defaultSize: CGSize(width: 680, height: 720)
    ) { scene in
        SceneWindows.watch(scene) { _, _ in ModelsBridge.current?.windowOpened() }
        return ModelsPanel(store: .shared)
    }
    .withMinimumSize(CGSize(width: 620, height: 560))

    /// The Prompt Builder window (Generate ▸ Prompt Builder…: `PromptBuilderPanel`, kept in step by
    /// `PromptBuilderBridge.window`): pick the model, copy the result or refine it in a chat. The draft is kept
    /// between launches.
    static let promptBuilder = RetainedScene(
        "Prompt Builder", id: promptBuilderSceneID, kind: .single, defaultSize: CGSize(width: 1000, height: 720)
    ) { scene in
        SceneWindows.watch(scene, opened: { _, view in
            PromptBuilderBridge.window?.hostView = view
            PromptBuilderBridge.window?.windowOpened()
        }, closed: { PromptBuilderBridge.window?.windowClosed() })
        return PromptBuilderPanel(store: .window)
    }
    .withMinimumSize(CGSize(width: 880, height: 600))

    /// The Settings window (Settings…, ⌘,): the General and Coding Agent tabs under one tab bar (`SettingsWindow`,
    /// kept in step by `SettingsBridge` and `AgentSettingsBridge`; its mount and unmount say it opened and closed).
    static let settings = RetainedScene(
        "Settings", id: settingsSceneID, kind: .settings, defaultSize: CGSize(width: 600, height: 720)
    ) { scene in
        SceneWindows.watch(scene) { _, _ in }
        return SettingsWindow(scene: scene, store: .shared)
    }

    // MARK: Lifecycle

    /// Before the menu bar and any window: the folders and settings of an install from before the rename, Claude
    /// Code's launch, the fonts AppKit's views draw in, the model and its bridges, the appearance.
    private static func setup(migrating: Bool = true) {
        // An install from before the rename keeps its folders and settings; this runs before either is read.
        if migrating { LegacyMigration.run() }
        configureClaude()
        // JetBrains Mono for the app's AppKit views (the terminal, the text edit menu); the trees draw their own.
        TextFont.registerBundledFonts()
        let model = AppModel()
        self.model = model
        // The UI-control pill ChatKit shows while the agent uses another app: a MetalGraphics tree in a panel.
        UIControlPillWindow.install()
        Bridges.install(model: model, store: ModelStore())
        AppAppearance.follow()
    }

    /// How the `claude` CLI is launched for Claude models (before the model catalog first looks for the binary).
    private static func configureClaude() {
        let env = ProcessInfo.processInfo.environment
        var launch = ClaudeLaunch.standard
        launch.binary = env["AISTUDIO_CLAUDE_BIN"].map { URL(fileURLWithPath: $0) }
        if ServerConnection.isAutomatedRun {  // smoke tests: a throwaway config folder
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("aistudio-claude-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            launch.configDir = dir
            launch.workDir = dir.appendingPathComponent("work", isDirectory: true)
        }
        launch.token = { SavedToken.claude.read() ?? env["AISTUDIO_CLAUDE_TOKEN"] }
        ClaudeCode.configure(launch)
    }

    private static func willFinishLaunching() {
        // Messages, prompts and commands are typed for models and shells: "--name" must stay "--name", not "—name",
        // and quotes straight. Off by default in this app (before any text view exists); Edit › Substitutions still
        // turns them back on, and that choice is kept.
        let d = AppDefaults.shared
        let own = Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) } ?? [:]
        for key in ["NSAutomaticDashSubstitutionEnabled", "NSAutomaticQuoteSubstitutionEnabled"] where own[key] == nil {
            d.set(false, forKey: key)
        }
        // Smoke and check runs and automation sessions ignore AppKit's saved window state (registration domain only,
        // so the user's own setting is untouched). The scenes' windows are the library's to restore.
        let automated = ProcessInfo.processInfo.environment["METALGRAPHICS_AUTOMATION_MODE"] != nil
        if SmokeTest.isLaunchHookRun || automated { d.register(defaults: ["ApplePersistenceIgnoreState": true]) }
    }

    private static func didFinishLaunching() {
        guard let model else { return }
        // Started from a shell, the app still comes to the front (the library's activation is the polite one).
        if !SmokeTest.headless { NSApp.activate(ignoringOtherApps: true) }
        TextEditMenu.install()
        // MetalGraphics' MCP automation, when its server launched the app (docs/Automation.md).
        AIStudioAutomation.enableIfRequested()
        // The agent link, for MetalGraphics' Agent app: debug builds, not in automated runs (AIStudioAgentLink).
        AIStudioAgentLink.serveIfWanted()
        // Preview files only live for one session.
        try? FileManager.default.removeItem(at: previewDirectory)
        // LoRA links: the saved keys (Models window), read only when a site asks for one.
        LoRASources.tokenProvider = { host in
            let env = ProcessInfo.processInfo.environment
            switch host {
            case .civitai: return SavedToken.civitai.read() ?? env["CIVITAI_TOKEN"]
            case .huggingface: return SavedToken.huggingFace.read() ?? env["HF_TOKEN"]
            case .direct: return nil
            }
        }
        // This Mac: the local server for llama.cpp models, started when uv, its sources and llama.cpp are all here
        // (cheap: no model loads until a chat asks for one). Otherwise the first refresh of This Mac starts it.
        let local = LocalServer.shared
        if !ServerConnection.isAutomatedRun, local.available, local.llamaServer != nil {
            Task { await local.start() }
        }
        // What the main window's appearing started: the model loaded at launch (when the setting says so) and the
        // language models' client. Not in a headless run, as before.
        if !SmokeTest.headless {
            Task { @MainActor in
                if model.autoloadModel { model.preloadModel(atLaunch: true) }
                model.llm.start()
            }
        }
        // Smoke tests (AIStudioSmoke), set by the executable before launch.
        launchHooks?()
        startLaunchArgumentHooks(model)
    }

    /// `--install-links`, `--install-llm`, `--open` (with `--generate`) and `--export-presets`.
    private static func startLaunchArgumentHooks(_ model: AppModel) {
        if let file = SmokeTest.argument("--install-links") {
            Task { @MainActor in
                let ok = await InstallLinks.run(model, file: file, server: SmokeTest.argument("--install-server"))
                exit(ok ? 0 : 1)
            }
        }
        if let link = SmokeTest.argument("--install-llm") {
            Task { @MainActor in
                let ok = await InstallLLM.run(model, link: link)
                exit(ok ? 0 : 1)
            }
        }
        // `--open <graph.json|png|mp4…>` opens a graph at launch; `--generate` also queues it, like pressing Generate.
        if let path = SmokeTest.argument("--open") {
            Task { @MainActor in
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                              relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                guard model.open(url.standardizedFileURL, undoManager: nil) else { return }
                if CommandLine.arguments.contains("--generate") {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    model.enqueue(undoManager: nil)
                }
            }
        }
        if let dir = SmokeTest.argument("--export-presets") {
            Task { @MainActor in
                let only = SmokeTest.argument("--only").map { Set($0.split(separator: ",").map(String.init)) }
                let ok = PresetExport.run(model, to: URL(fileURLWithPath: dir), only: only)
                exit(ok ? 0 : 1)
            }
        }
    }

    /// Open tabs and their unsaved changes come back on the next launch; what runs beside the app stops with it.
    private static func willTerminate() {
        if let model {
            for doc in model.chats + model.helperChats { model.chatsModel.flushOpenFiles(doc) }
            // A reply streaming in the background is stopped and saved (the tab's text stays).
            for doc in model.chats + model.helperChats {
                if doc.isStreaming || doc.permission != nil || doc.question != nil || doc.plan != nil {
                    model.chatsModel.stopReply(doc)
                    model.chatsModel.saveChat(doc)
                }
            }
            model.chats.forEach {
                $0.jobs.stopAll()
                model.chatsModel.closeTerminals($0)
            }
            model.saveSession()
        }
        // MCP servers' processes stop with the app (a short wait).
        if let hub = model?.chatsModel.mcpHub {
            let done = DispatchSemaphore(value: 0)
            Task.detached { await hub.shutdown(); done.signal() }
            _ = done.wait(timeout: .now() + 1)
        }
        ClaudeCode.shutdown()
        LocalServer.shared.stop()
    }
}

/// The AppKit window a scene's tree draws in, found once main gets to it: named after its scene
/// (`NSWindow.identifier`, which `⌘W` and automation read) and handed to the code that needs it (the bridges'
/// anchors, the Prompt Builder's open state).
enum SceneWindows {
    /// Called from a scene's root closure, on the window's thread. `opened` runs on main with the window and the view
    /// the tree draws into (both nil in a headless session, which has no AppKit window); `closed`, when given, as the
    /// window closes.
    nonisolated static func watch(
        _ scene: WindowScene, opened: @escaping @MainActor @Sendable (NSWindow?, NSView?) -> Void,
        closed: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let handle = scene.handle else { return }
        let sceneID = scene.sceneID
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let window = NSApp.windows.first(where: { ($0.contentView as? MetalWindowView)?.handle === handle }),
                      let view = window.contentView else {
                    // A headless session's window has no AppKit window: what its opening starts still runs.
                    if AIStudioShell.isHeadlessSession { opened(nil, nil) }
                    return
                }
                window.identifier = NSUserInterfaceItemIdentifier(sceneID)
                opened(window, view)
                if let closed { onClose(window, closed) }
            }
        }
    }

    @MainActor private static var closing: [ObjectIdentifier: @MainActor () -> Void] = [:]
    @MainActor private static var observer: (any NSObjectProtocol)?

    @MainActor private static func onClose(_ window: NSWindow, _ run: @escaping @MainActor () -> Void) {
        closing[ObjectIdentifier(window)] = run
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow,
                      let run = closing.removeValue(forKey: ObjectIdentifier(window)) else { return }
                run()
            }
        }
    }
}
