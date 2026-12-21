import Agent
import AppKit
import CharacterCore
import GraphRuntime
import LLMClient
import ImageIO
import MGDesign
import MLX
import AIStudioLibrary
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import MovieCore
import PromptStudio
import SwiftUI
import Characters
import StudioUI
import ChatKit

/// `AIStudioApp --snapshot <dir>` renders the main window offscreen in a few representative states and exits.
/// Used to check layouts without driving the GUI by hand. Runs against a throwaway library. The window's MetalGraphics
/// tree is a Metal layer, which an offscreen render can't capture: the shots draw the SwiftUI it hosts (a chat, the
/// Graph Helper, a SwiftUI sidebar panel) with `SnapshotWindow`, and the window's sheets over it.
@MainActor
enum Snapshot {
    static let store = ModelStore()

    static var requestedDirectory: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    static func makeModel(_ outputs: URL) -> AppModel {
        let m = AppModel(persistSettings: false, autoloadModel: false)
        m.store = store
        m.outputDirectory = outputs.path
        m.modelStatus = "Qwen-Image 2.1 (qwen-turbo-mlx)"
        return m
    }

    /// Shows one sidebar panel in the next renders.
    static func panel(_ p: SidebarPanel?) {
        let d = AppDefaults.shared
        if let p { d.set(p.rawValue, forKey: "sidebarPanel"); d.set(true, forKey: "sidebarOpen") }
        else { d.set(false, forKey: "sidebarOpen") }
    }

    static func renderAll(to dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // `--only characters`: just the character sheets.
        if SmokeTest.argument("--only") == "characters" { await renderCharacters(to: dir); return }
        if SmokeTest.argument("--only") == "prompt-engine" { await renderPromptEngine(to: dir); return }
        let projectOutputs = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs")
        let defaults = AppDefaults.shared
        let saved = ["sidebarPanel", "sidebarOpen", "historyGrid", "assetsTab", "wireStyle", "showModelWires", "showMinimap",
                     "snapToGrid", "appearance"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (k, v) in saved { if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) } } }
        // Every render is written twice, light and dark (`-light.png`, `-dark.png`), following the window's appearance.
        defaults.set(MGAppearance.system.rawValue, forKey: "appearance")
        print("font: \(MGFonts.description)")

        // 1–30, the main window's workflow states (the canvas with its run states and live preview, the inspector on
        // each node, the results pane and its A/B compare, the viewer, media results, the sidebar's panels and the
        // Models window), are MetalGraphics now: a Metal layer isn't captured offscreen, so their goldens are
        // MGSurfacesTests' (main-window-*, graph-canvas-*, inspector-*, results-*, viewer-*, and each panel's).
        // 11 is the Settings window's SwiftUI tab (its General tab is MetalGraphics).
        let model = makeModel(projectOutputs)
        await render(CodingAgentSettingsTab().mgWindow("Settings").environment(model).environment(store),
                     to: dir.appendingPathComponent("11-settings.png"), size: CGSize(width: 600, height: 900))
        let m = makeModel(projectOutputs)
        await renderChrome(m, to: dir)
        await renderCharacters(to: dir)
        await renderPromptEngine(to: dir)
    }

    /// 78–79: a prompt engine run's card (the Studio panel's Prompt drafts card shows it), part way with two tries
    /// judged (78), finished with the second try chosen (79). The tries are flat dummy pictures; nothing runs.
    static func renderPromptEngine(to dir: URL) async {
        let m = makeModel(dir)
        func dummy(_ name: String, hue: Double, cropped: Bool) -> String {
            let url = dir.appendingPathComponent("engine-\(name).png")
            let img = NSImage(size: NSSize(width: 240, height: 340))
            img.lockFocus()
            NSColor(hue: hue, saturation: 0.25, brightness: 0.92, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 240, height: 340).fill()
            NSColor(hue: hue, saturation: 0.5, brightness: 0.5, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 95, y: cropped ? 150 : 250, width: 50, height: 60)).fill()
            NSBezierPath(roundedRect: NSRect(x: 85, y: cropped ? -40 : 30, width: 70, height: cropped ? 190 : 220),
                         xRadius: 20, yRadius: 20).fill()
            img.unlockFocus()
            if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
            return url.path
        }
        let prompt = "photo of a 30-year-old adult woman standing in a sunlit kitchen, whole body in frame from head to toe, feet and shoes visible on the floor, white cabinets, bright morning light"
        let t1 = EngineTry(n: 1, model: .sdxl, prompt: prompt, negative: "cartoon, blurry, child, minor, teen, underage", seed: 1099,
                           file: dummy("1", hue: 0.1, cropped: true), costUSD: 0.012, seconds: 14)
        var t2 = t1
        t2.n = 2
        t2.seed = 1099
        t2.prompt = "(full body:1.3), " + prompt
        t2.file = dummy("2", hue: 0.12, cropped: false)
        for (i, finished) in [false, true].enumerated() {
            let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-27b-abliterated")
            let s = PromptEngineSession(app: m.promptsModel, idea: "a woman standing in a sunlit kitchen", llm: key)
            let r = s.record
            r.checklist = ["one woman", "adult, clearly 18 or older", "standing", "whole body in frame, head to toe",
                           "kitchen with cabinets", "sunlight in the room"]
            r.tries = [t1, t2]
            r.verdicts = [EngineVerdict(attempt: 1, pass: false, issues: ["cut at the knees: the feet aren't in frame"],
                                        change: "weight the framing: (full body:1.3) first, same seed")]
            r.gpuUSD = 0.024
            r.llmUSD = 0.041
            r.status = "Judging try 2…"
            if finished {
                r.verdicts.append(EngineVerdict(attempt: 2, pass: true))
                r.status = "Done"
                r.finish(best: 2, notes: "Weighting the full-body framing at the front of the prompt brought the feet into frame with the same seed.")
            }
            await render(PromptEngineRunView(running: false, error: nil, record: r, useTitle: "Use in Node", onUse: { _ in }, copied: .constant(false))
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(MG.windowBackground).environment(m),
                         to: dir.appendingPathComponent("\(78 + i)-prompt-engine-\(finished ? "finished" : "running").png"),
                         size: CGSize(width: 620, height: finished ? 860 : 720))
        }
    }

    /// 61c: a group chat, both characters answering in turn, each with their name. The character sheets' shots
    /// (61–64) are MGStudiosTests' goldens since they moved to MetalGraphics (phase 5.6); this one is the chat's.
    static func renderCharacters(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let mia = CharacterTemplates.make(CharacterTemplates.all[0])
        m.characters = [mia, CharacterTemplates.make(CharacterTemplates.all[2])]
        let other = m.characters[1]
        let key = LLMKey(serverID: "snapshot", modelID: "dolphin-venice-24b-fp8")
        var g = ChatTranscript(title: "\(mia.name) and \(other.name)", serverID: key.serverID, modelID: key.modelID)
        g.characterIDs = [mia.id, other.id]
        g.sceneID = "coffee"
        g.append(ChatTurn(role: .user, text: "Hi you two! What are you both up to tonight?"))
        var a = ChatTurn(role: .assistant, text: "Closing up the café, then painting till late. Want to swing by? ☕", model: key.modelID)
        a.speaker = mia.id
        g.append(a)
        var b = ChatTurn(role: .assistant, text: "Sketching a library façade. \(mia.name), save me a cup too.", model: key.modelID)
        b.speaker = other.id
        g.append(b)
        g.append(ChatTurn(role: .user, text: "\(other.name), what's the library like?"))
        var c3 = ChatTurn(role: .assistant, text: "Brutalist, all concrete fins. Ugly in daylight, gorgeous at dusk.", model: key.modelID)
        c3.speaker = other.id
        g.append(c3)
        let groupDoc = ChatDocument(transcript: g)
        m.chats = [groupDoc]
        m.activeChatID = groupDoc.id
        panel(.chats)
        await render(m, to: dir.appendingPathComponent("61c-character-group-chat.png"))
        m.chats = []
        m.activeChatID = nil
        panel(nil)
    }

    /// 41–49: the design system's own menus, picker, tooltips, alert, prompt, file pickers and controls.
    static func renderChrome(_ model: AppModel, to dir: URL) async {
        let session = MGMenuSession(items: [], window: nil)
        func menu(_ items: [MGMenuItem], highlighted: Int? = nil, searchable: Bool = false, query: String = "",
                  width: CGFloat = 0) -> some View {
            let level = MGMenuLevel(items: items, searchable: searchable)
            level.query = query
            level.highlighted = highlighted
            level.minWidth = width
            let size = level.size(maxHeight: 420)
            level.frame = CGRect(origin: .zero, size: size)
            return MGMenuView(level: level, session: session).frame(width: size.width, height: size.height)
        }
        // The design system's menu (the canvas's own menus are MetalGraphics now): Align's items.
        let align = MGMenuItem.alignItems(count: 3) { _ in }
        await render(onCanvas(menu(align, highlighted: 1)), to: dir.appendingPathComponent("41-context-menu.png"),
                     size: CGSize(width: 320, height: 300))
        let models = ["Qwen-Image 2.1", "Qwen-Image Edit", "FLUX.1 [dev]", "FLUX.1 [schnell]", "LTX-Video 2", "Wan 2.2 T2V",
                      "Wan 2.2 I2V", "Stable Audio Open", "ACE-Step", "Kokoro", "SDXL Turbo", "SD 3.5 Medium", "Qwen3 4B"]
        await render(onCanvas(VStack(alignment: .leading, spacing: 4) {
            MGPicker(selection: .constant("Qwen-Image 2.1"), options: models.map { ($0, $0) })
            menu(models.filter { $0.localizedCaseInsensitiveContains("qw") }.map { MGMenuItem.button($0, checked: $0 == "Qwen-Image 2.1") {} },
                 highlighted: 0, searchable: true, query: "qw", width: 220)
        }), to: dir.appendingPathComponent("42-picker-search.png"), size: CGSize(width: 360, height: 260))
        await render(onCanvas(VStack(alignment: .leading, spacing: 16) {
            let short = "Queue the current workflow (⌘↩)"
            MGTooltipView(text: short, card: false).frame(width: MGTooltipController.size(of: short).width,
                                                          height: MGTooltipController.size(of: short).height)
            let long = "Qwen-Image 2.1 (qwen-turbo-mlx) — MLX active memory 24.1 of 128 GB · click for loaded models"
            MGTooltipView(text: long, card: true).frame(width: MGTooltipController.size(of: long).width,
                                                        height: MGTooltipController.size(of: long).height)
        }), to: dir.appendingPathComponent("43-tooltips.png"), size: CGSize(width: 480, height: 160))

        // The alert, the rename prompt and both file pickers, on the window.
        AppDefaults.shared.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        _ = model.newTab()
        if let te = model.firstNode(ofType: "TextEncode") {
            model.setLiteral(.string("A lighthouse at dusk"), node: te.id, input: "prompt", undoManager: model.activeUndoManager)
        }
        TabCommands.close(model.active, model: model)
        await render(model, to: dir.appendingPathComponent("44-alert.png"))
        if let top = model.presenter.top { model.presenter.dismiss(top.id) }
        model.presenter.present(id: "rename") {
            MGPromptSheet(title: "Rename “Fox at Sunrise”", actionTitle: "Rename", text: "Fox at Sunrise") { _ in }
        }
        await render(model, to: dir.appendingPathComponent("45-rename.png"))
        model.presenter.dismiss("rename")
        model.chooseAsset([.image], title: "Image", message: "Images from elsewhere are copied into Assets › Input.") { _ in }
        await render(model, to: dir.appendingPathComponent("46-file-open.png"))
        model.presenter.dismiss("file-picker")
        TabCommands.saveAs(model.active, model: model)
        await render(model, to: dir.appendingPathComponent("47-file-save.png"))
        model.presenter.dismiss("file-picker")

        // Controls, and a list with its scroll thumb showing.
        MGScrollDebug.alwaysVisible = true
        await render(onCanvas(ControlGallery()), to: dir.appendingPathComponent("48-controls.png"), size: CGSize(width: 560, height: 360))
        MGScrollDebug.alwaysVisible = false
    }

    /// Content on the window background, centred (for surfaces rendered on their own).
    static func onCanvas<V: View>(_ v: V) -> some View {
        v.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(MG.windowBackground)
    }

    /// A sheet's content with the presenter's chrome, on the dimmed window background.
    static func sheet<V: View>(_ v: V) -> some View {
        v.mgSheetChrome().padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(MG.windowBackground)
            .overlay(MG.scrim.allowsHitTesting(false).opacity(0.0))
    }

    struct ControlGallery: View {
        @State private var slider = 0.4
        @State private var steps = 4
        @State private var on = true
        @State private var mode = "Brush"

        var body: some View {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    MGFormRow("Brush") { MGSlider(value: $slider, in: 0...1).frame(width: 180) }
                    MGFormRow("Batch") { HStack { Text("\(steps) runs").foregroundStyle(MG.secondaryLabel); MGStepper(value: $steps, in: 1...16) } }
                    MGFormRow("Style") { MGPicker(selection: $mode, options: [("Brush", "Brush"), ("Eraser", "Eraser")]) }
                    MGFormRow("Add") { MGMenuButton("Add to Workflow") { MGMenuItem.button("Hi-res Fix") {} } }
                    MGProgress(value: 0.62).frame(width: 220)
                    MGProgress().frame(width: 220)
                    HStack(spacing: 14) {
                        MGSpinner().controlSize(.mini)
                        MGSpinner().controlSize(.small)
                        MGSpinner()
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(1..<40) { i in Text("Workflow \(i)").mgRow(selected: i == 3) }
                    }
                }
                .mgScrollIndicators()
                .frame(width: 200, height: 300)
                .background(RoundedRectangle(cornerRadius: MGRadius.md).fill(MG.contentBackground))
            }
        }
    }

    static let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    /// `foo.png` → `foo-light.png` / `foo-dark.png`.
    static func variant(_ url: URL, _ name: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(name).png")
    }

    static func render<V: View>(_ view: V, to url: URL, size: CGSize) async {
        for (name, appearance) in appearances {
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: view.mgRoot().frame(width: size.width, height: size.height))
            window.contentView = host
            window.orderFrontRegardless()
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let out = variant(url, name)
            if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: out) }
            window.close()
            print("wrote \(out.path)")
        }
    }

    static func render(_ model: AppModel, to url: URL, size: CGSize = CGSize(width: 1440, height: 900)) async {
        for (name, appearance) in appearances {
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size),
                                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: ContentView(snapshot: true).environment(model).environment(store)
                .environment(model.presenter).defaultAppStorage(MetalGraphicsPreview.appStorage).mgRoot()
                .frame(width: size.width, height: size.height))
            window.contentView = host
            window.orderFrontRegardless()
            try? await Task.sleep(nanoseconds: 1_200_000_000)  // let layout, tasks and thumbnails settle
            host.layoutSubtreeIfNeeded()
            let view = window.contentView!.superview ?? host
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let out = variant(url, name)
            if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: out) }
            window.close()
            print("wrote \(out.path)")
        }
    }
}

/// The main window as the snapshot can draw it: the SwiftUI its tree hosts, side by side as the tree places it (the
/// sidebar's SwiftUI panel, a 3D object in front instead of the workflow). The tree's
/// own surfaces are left blank: their goldens are MGSurfacesTests'.
struct SnapshotWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarPanel", store: AppDefaults.shared) private var panelRaw = SidebarPanel.workflows.rawValue
    @AppStorage("sidebarOpen", store: AppDefaults.shared) private var sidebarOpen = true

    var body: some View {
        let swiftUIPanel = [SidebarPanel.objects, .chats, .servers].contains(SidebarPanel(rawValue: panelRaw))
        HStack(spacing: 0) {
            Color.clear.frame(width: 44)
            if sidebarOpen {
                Group { if swiftUIPanel { MainSidebarPanel() } else { Color.clear } }.frame(width: 270)
                Divider()
            }
            // A 3D object in front; the chats and the Graph Helper are the tree's (MGChatTests' chat-* goldens).
            Group { if model.workflowInFront || model.welcomeInFront { Color.clear } else { MainCentre() } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 52)
        .background(MG.windowBackground)
    }
}
