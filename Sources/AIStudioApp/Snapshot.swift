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
/// Used to check layouts without driving the GUI by hand. Runs against a throwaway library.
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
        if SmokeTest.argument("--only") == "prompt-builder" { await renderPromptBuilder(to: dir); return }
        if SmokeTest.argument("--only") == "prompt-engine" { await renderPromptEngine(to: dir); return }
        if SmokeTest.argument("--only") == "prompt-engine-node" { await renderPromptEngineNode(to: dir); return }
        if SmokeTest.argument("--only") == "chat" { await renderChat(to: dir); return }
        if SmokeTest.argument("--only") == "prompt-chat" { await renderPromptChat(to: dir); return }
        let projectOutputs = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs")
        let defaults = AppDefaults.shared
        let saved = ["sidebarPanel", "sidebarOpen", "historyGrid", "assetsTab", "wireStyle", "showModelWires", "showMinimap",
                     "snapToGrid", "appearance"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (k, v) in saved { if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) } } }
        // Every render is written twice, light and dark (`-light.png`, `-dark.png`), following the window's appearance.
        defaults.set(MGAppearance.system.rawValue, forKey: "appearance")
        print("font: \(MGFonts.description)")

        let model = makeModel(projectOutputs)
        // Start from the newest image (smoke tests leave audio and video items on top of the history).
        let newestImage = model.history.first { $0.kind == .image }
        if let newestImage { model.show(newestImage) }
        // A couple of saved workflows for the library panel.
        _ = model.saveAs(model.active, name: "Fox at Sunrise")
        let v = model.openPreset(model.preset(id: "ltx-t2v")!)
        _ = model.saveAs(v, name: "Clips/Snow Walk")
        model.newWorkflowFolder(in: nil)
        model.activate(model.tabs[0].id)

        // 1. A workflow tab with its result in the results pane, the library open.
        panel(.workflows)
        await render(model, to: dir.appendingPathComponent("1-workflow.png"))

        // 2. Mid-run: queue, node states, the live preview under the sampler, a second (unsaved) tab.
        let g = model.graph
        model.queue = [
            QueueItem(graph: g, title: "A red fox standing in fresh snow at sunrise", seed: 1,
                      status: .done(seconds: 52.6), workflow: "Fox at Sunrise"),
            QueueItem(graph: g, title: "A cozy coffee shop storefront with a wooden sign", seed: 7,
                      status: .running(step: 3, total: 8), docID: model.activeTabID, workflow: "Fox at Sunrise"),
            QueueItem(graph: g, title: "A lighthouse at dusk, long exposure", seed: 42, workflow: "Untitled 2"),
        ]
        model.runningDocID = model.activeTabID
        model.nodeStates = ["model": .done(seconds: 0.1, peakMemory: nil), "prompt": .cached,
                            "latent": .cached, "sampler": .running(step: 3, total: 8)]
        model.active.previewImage = model.displayedImage
        model.active.previewNode = "sampler"
        model.setLiteral(.string("A cozy coffee shop storefront with a wooden sign"), node: "prompt", input: "prompt", undoManager: nil)
        panel(.queue)
        await render(model, to: dir.appendingPathComponent("2-running.png"))
        model.queue = []
        model.runningDocID = nil
        model.active.previewImage = nil
        model.active.previewNode = nil

        // 3. A selected sampler; 4. the Text Encode inspector (assistant, style); 5. the Load Model menu.
        model.nodeStates = ["model": .done(seconds: 0.1, peakMemory: nil), "prompt": .done(seconds: 3.3, peakMemory: 22_600_000_000),
                            "latent": .cached, "sampler": .done(seconds: 41.2, peakMemory: 24_000_000_000)]
        if let newestImage { model.active.record([EngineOutput(node: "save", kind: .image, image: model.displayedImage, url: newestImage.url)]) }
        model.selection = ["sampler"]
        panel(nil)
        await render(model, to: dir.appendingPathComponent("3-sampler-selected.png"))
        model.setStyle("Cinematic", node: "prompt", undoManager: nil)
        model.selection = ["prompt"]
        await render(model, to: dir.appendingPathComponent("4-text-encode.png"))
        model.selection = ["model"]
        await render(model, to: dir.appendingPathComponent("5-load-model.png"))
        model.setStyle(nil, node: "prompt", undoManager: nil)
        model.selection = []

        // 6–10. Add to Workflow chains on the inpaint preset with a generated picture; the mask editor on its own.
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let ref = newestImage?.url ?? cwd.appendingPathComponent("examples/inpaint-mask.png")
        let mask = cwd.appendingPathComponent("examples/inpaint-mask.png")
        let inpaint = model.openPreset(model.preset(id: "qwen-inpaint")!)
        if let src = model.referenceImageNode?.id {
            model.setLiteral(.string(ref.path), node: src, input: "path", undoManager: nil)
            if let m = model.graph[AppModel.inpaintIDs.mask]?.id { model.setLiteral(.string(mask.path), node: m, input: "path", undoManager: nil) }
            panel(.presets)
            await render(model, to: dir.appendingPathComponent("6-inpaint-preset.png"))
            model.selection = [src]
            await render(model, to: dir.appendingPathComponent("7-load-image-inspector.png"))
            model.selection = []
            await render(sheet(MaskEditorView(imageURL: ref, existingMask: mask, saveDirectory: dir) { _ in }),
                         to: dir.appendingPathComponent("8-mask-editor.png"), size: CGSize(width: 900, height: 760))
            model.add(.outpaint)
            model.setHiRes(true, undoManager: nil)
            model.groupAddedChain(.hires)
            await render(model, to: dir.appendingPathComponent("9-outpaint-hires.png"))
            panel(nil)
            await render(model, to: dir.appendingPathComponent("10-workflow-inspector.png"))
            print("graph: " + model.graph.jsonString())
            await renderEditor(model, inpaint, to: dir)
        }
        model.closeTab(inpaint.id)

        // 11. Settings; 12–14. the XY plot sheet, the preset gallery and save as preset, on the window.
        // The Coding Agent tab: the General tab is drawn by MetalGraphics, which an offscreen SwiftUI render can't show.
        await render(CodingAgentSettingsTab().mgWindow("Settings").environment(model).environment(store),
                     to: dir.appendingPathComponent("11-settings.png"), size: CGSize(width: 600, height: 900))
        panel(.workflows)
        for (n, id, view) in [(12, "plot", AnyView(PlotSheet())), (13, "gallery", AnyView(PresetGallery())),
                              (14, "save-preset", AnyView(SavePresetSheet()))] {
            model.presenter.present(id: id) { view }
            await render(model, to: dir.appendingPathComponent("\(n)-\(["plot-sheet", "preset-gallery", "save-preset"][n - 12]).png"))
            model.presenter.dismiss(id)
        }

        // 15–17. A/B compare in the results pane; 18. the viewer; 19. history as a grid in the Queue panel.
        let images = model.history.indices.filter { model.history[$0].kind == .image }
        if images.count >= 2 {
            model.history[images[1]].isFavorite = true
            model.show(model.history[images[0]])
            model.compare(with: model.history[images[1]].url)
            panel(nil)
            for (i, mode) in CompareMode.allCases.enumerated() {
                model.compareMode = mode
                await render(model, to: dir.appendingPathComponent("\(15 + i)-compare-\(mode.rawValue.lowercased().replacingOccurrences(of: " ", with: "-")).png"))
            }
            model.endCompare()
            model.openViewer()
            await render(model, to: dir.appendingPathComponent("18-viewer.png"))
            model.viewerResult = nil
        }
        defaults.set(true, forKey: "historyGrid")
        defaults.set("output", forKey: "assetsTab")
        panel(.assets)
        await render(model, to: dir.appendingPathComponent("19-assets-output.png"))

        // 20–22. Graph structure on a fresh default graph, built with the same AppModel calls as the editor:
        // a Reroute on the model wire, a Note, a group, then prompt/latent/sampler collapsed into a subgraph.
        let s = makeModel(projectOutputs)
        s.insertReroute(into: "sampler", input: "model", at: GraphPoint(x: 470, y: 230), undoManager: nil)
        s.addNode(type: "Note", at: GraphPoint(x: 40, y: 360), undoManager: nil)
        if let note = s.selection.first {
            s.setEditorLiteral(.string("Prompt, size and sampler live in the subgraph. Double-click it to edit."),
                               node: note, input: "text", undoManager: nil)
        }
        s.selection = ["model"]
        s.groupSelection(undoManager: nil)
        s.updateGroup(s.selectedGroup ?? "", actionName: "", undoManager: nil) { $0.title = "Model" }
        s.selectedGroup = nil
        s.selection = ["prompt", "latent", "sampler"]
        s.collapseSelection(undoManager: nil)
        s.selection = []
        panel(.nodes)
        await render(s, to: dir.appendingPathComponent("20-structure-graph.png"))
        if let inst = s.graph.nodes.first(where: { $0.type == Graph.subgraphType })?.id {
            s.enterSubgraph(inst)
            await render(s, to: dir.appendingPathComponent("21-inside-subgraph.png"))
            s.exitSubgraph()
            s.selection = [inst]
            await render(s, to: dir.appendingPathComponent("22-subgraph-inspector.png"))
        }
        print("structured: " + s.graph.jsonString())
        print("structured-valid: \(s.validationError ?? "ok")")

        // 23–28. Media presets with results: video, sound, music and speech tabs; the Models window; loaded models.
        let m = makeModel(projectOutputs)
        let tone = MediaOps.mix(MediaOps.tone(frequency: 220, seconds: 3, sampleRate: 48000),
                                MediaOps.tone(frequency: 660, seconds: 1, sampleRate: 48000, amplitude: 0.6), offset: 1)
        let audioURL = dir.appendingPathComponent("snapshot-audio.wav")
        try? await MediaIO.writeAudio(tone, to: audioURL)
        let videoURL = dir.appendingPathComponent("snapshot-video.mp4")
        try? await MediaIO.writeVideo(MediaOps.testPattern(width: 640, height: 360, frames: 48, fps: 24), audio: tone, to: videoURL)
        let poster = await MediaIO.posterFrame(videoURL)
        let vt = m.openPreset(m.preset(id: "ltx-t2v")!)
        vt.record([EngineOutput(node: "save", kind: .video, image: poster, url: videoURL)])
        panel(.presets)
        await render(m, to: dir.appendingPathComponent("23-video-result.png"))
        m.openViewer()
        await render(m, to: dir.appendingPathComponent("24-video-viewer.png"))
        m.viewerResult = nil
        for (i, id) in ["sound", "music", "speech"].enumerated() {
            let t = m.openPreset(m.preset(id: id)!)
            t.record([EngineOutput(node: "save", kind: .audio, image: nil, url: audioURL)])
            if id == "speech" { m.selection = ["speak"] }
            await render(m, to: dir.appendingPathComponent("\(25 + i)-\(id)-result.png"))
        }
        // 30. Assets › Input with an image, a mask, a video and a sound; a Load Image node using one.
        let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        m.importAssets([audioURL, videoURL] + (newestImage.map { [$0.url] } ?? []))
        m.importAssets([cwdURL.appendingPathComponent("examples/inpaint-mask.png")], asMask: true)
        let edit = m.openPreset(m.preset(id: "qwen-edit")!)
        if let ref = m.referenceImageNode?.id, let img = m.assets.first(where: { $0.kind == .image }) {
            m.setLiteral(.string(img.relativePath), node: ref, input: "path", undoManager: nil)
            m.selection = [ref]
        }
        defaults.set("input", forKey: "assetsTab")
        panel(.assets)
        await render(m, to: dir.appendingPathComponent("30-assets-input.png"))
        m.selection = []
        m.closeTab(edit.id)
        let st = ModelStore()
        st.adopt(m.modelPath)
        await render(ModelManagerView().mgWindow("Models").environment(m).environment(st),
                     to: dir.appendingPathComponent("28-models-window.png"), size: CGSize(width: 680, height: 900))
        m.loadedModels = [LoadedModel(key: "model:/Users/me/models/qwen-turbo-mlx", bytes: 24_100_000_000, pinned: false)]
        await render(onCanvas(MGPopoverSurface { LoadedModelsView().environment(m) }
                        .frame(width: 320, height: LoadedModelsView.height(m))),
                     to: dir.appendingPathComponent("29-loaded-models.png"), size: CGSize(width: 380, height: LoadedModelsView.height(m) + 60))

        await renderChat(to: dir)
        await renderInteractiveChat(to: dir)
        await renderCodingChat(to: dir)
        await renderGitChanges(to: dir)
        await renderFlowPanel(to: dir)
        await renderGraphHelper(to: dir)
        await renderPromptChat(to: dir)
        await renderLLMSettings(to: dir)
        await renderLLMContext(to: dir)
        await renderChrome(m, to: dir)
        await renderCharacters(to: dir)
        await renderPromptBuilder(to: dir)
        await renderPromptEngine(to: dir)
        await renderPromptEngineNode(to: dir)
    }

    /// 80: the Prompt Engine node in the graph (the cloud-prompt-engine preset) wired into Cloud SDXL, selected so the
    /// inspector shows its section and character picker, with a flat dummy picture as the run's result.
    static func renderPromptEngineNode(to dir: URL) async {
        let m = makeModel(dir)
        var mia = AppModel.Companion(name: "Mia", age: 29, gender: "woman")
        mia.artModel = ArtModel(family: .sdxl)
        _ = m.charactersModel.saveCharacter(mia)
        m.charactersModel.reloadCharacters()
        guard let preset = m.preset(id: "cloud-prompt-engine") else { print("no cloud-prompt-engine preset"); return }
        let tab = m.openPreset(preset)
        let url = dir.appendingPathComponent("engine-node-result.png")
        let img = NSImage(size: NSSize(width: 416, height: 608))
        img.lockFocus()
        NSColor(hue: 0.11, saturation: 0.22, brightness: 0.93, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 416, height: 608).fill()
        NSColor(hue: 0.11, saturation: 0.45, brightness: 0.5, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 178, y: 440, width: 60, height: 72)).fill()
        NSBezierPath(roundedRect: NSRect(x: 163, y: 60, width: 90, height: 370), xRadius: 26, yRadius: 26).fill()
        img.unlockFocus()
        if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
        let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        tab.record([EngineOutput(node: "save", kind: .image, image: cg, url: url)])
        m.selection = ["engine"]
        panel(nil)
        await render(m, to: dir.appendingPathComponent("80-prompt-engine-node.png"))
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

    /// 70–71: the Prompt Builder on a person (MiniMax, then a Pony SDXL fine-tune), 72 on a video with sound, 74 with
    /// two previews.
    static func renderPromptBuilder(to dir: URL) async {
        let m = makeModel(dir)
        var d = PromptBuilderDraft()
        d.model = .minimaxImage
        d.subject = "a jazz singer"
        d.traits = ["hairColor": ["auburn"], "hairStyle": ["long-wavy"], "body": ["curvy"], "clothes": ["elegant"]]
        d.action = "singing into a vintage microphone, eyes closed"
        d.place = "a dim cocktail bar"
        d.picks = ["medium": ["film-35mm"], "shot": ["medium"], "lighting": ["rim", "practical"], "mood": ["intimate"],
                   "palette": ["warm"], "lens": ["shallow-dof"]]
        for (i, model) in [PromptModel.minimaxImage, .sdxlPony].enumerated() {
            d.model = model
            await render(PromptBuilderView(draft: .constant(d)).mgWindow("Prompt Builder").environment(m),
                         to: dir.appendingPathComponent("\(70 + i)-prompt-builder-\(model.rawValue).png"),
                         size: CGSize(width: 1000, height: 1100))
        }
        var v = PromptBuilderDraft()
        v.model = .ltx23
        v.isPerson = false
        v.subject = "a red fox"
        v.action = "trots through fresh snow, stops and looks back at the camera"
        v.place = "snowy woods"
        v.picks = ["shot": ["wide"], "movement": ["tracking"], "time": ["sunrise"], "sound": ["wind-sound", "footsteps"]]
        await render(PromptBuilderView(draft: .constant(v)).mgWindow("Prompt Builder").environment(m),
                     to: dir.appendingPathComponent("72-prompt-builder-video.png"), size: CGSize(width: 1000, height: 900))
        // 74: the preview panel with two earlier previews (flat dummy pictures) and a new seed's price line.
        var shots: [PromptPreviewShot] = []
        for (i, hue) in [0.08, 0.55].enumerated() {
            var older = d
            older.model = .sdxl
            if i == 0 { older.traits["extras"] = ["freckles"] }
            let shot = PromptPreviewShot(file: "preview-dummy\(i).png", prompt: older.written?.prompt ?? "",
                                         negative: older.written?.negative ?? "", model: .sdxl, seed: older.seed,
                                         costUSD: 0.0031, draft: older)
            let img = NSImage(size: NSSize(width: 208, height: 304))
            img.lockFocus()
            NSColor(hue: hue, saturation: 0.4, brightness: 0.85, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 208, height: 304).fill()
            NSColor(hue: hue, saturation: 0.6, brightness: 0.55, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 64, y: 120, width: 80, height: 110)).fill()
            img.unlockFocus()
            try? FileManager.default.createDirectory(at: m.promptsModel.promptPreviewFolder, withIntermediateDirectories: true)
            if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: m.promptsModel.promptPreviewURL(shot))
            }
            shots.insert(shot, at: 0)
        }
        try? m.promptsModel.savePromptPreviews(shots)
        var p = d
        p.model = .sdxl
        await render(PromptBuilderView(draft: .constant(p)).mgWindow("Prompt Builder").environment(m),
                     to: dir.appendingPathComponent("74-prompt-builder-preview.png"), size: CGSize(width: 1000, height: 1300))
        // 75: the look in sections (face and body details picked) with the 18+ options on: their switch, and the
        // Nudity row (left unpicked: these snapshots stay SFW).
        let defaults = AppDefaults.shared
        let savedAdult = defaults.object(forKey: CharactersModel.adultOptionsKey)
        defaults.set(true, forKey: CharactersModel.adultOptionsKey)
        var f = d
        f.model = .chroma
        f.traits.merge(["faceShape": ["heart"], "eyeShape": ["almond"], "lips": ["full"], "makeup": ["soft-glam"],
                        "muscle": ["toned"], "bodyMarks": ["small-tattoos"]]) { $1 }
        await render(PromptBuilderView(draft: .constant(f)).mgWindow("Prompt Builder").environment(m),
                     to: dir.appendingPathComponent("75-prompt-builder-details.png"), size: CGSize(width: 1000, height: 2600))
        // 76: the look folded, so the chip rows below show the Nudity row.
        var n = f
        n.traits = [:]
        await render(PromptBuilderView(draft: .constant(n)).mgWindow("Prompt Builder").environment(m),
                     to: dir.appendingPathComponent("76-prompt-builder-nudity-row.png"), size: CGSize(width: 1000, height: 2000))
        if let savedAdult { defaults.set(savedAdult, forKey: CharactersModel.adultOptionsKey) } else { defaults.removeObject(forKey: CharactersModel.adultOptionsKey) }
        // 73: the sheet a Cloud SDXL node opens (Use in Node writes the prompt and negative).
        await render(sheet(PromptBuilderSheet(target: PromptBuilderTarget(id: "sdxl", model: .sdxl, takesNegative: true))
                        .environment(m)),
                     to: dir.appendingPathComponent("73-prompt-builder-sheet.png"), size: CGSize(width: 960, height: 760))
    }

    /// 61–63: the character gallery, the editor on a template, and a character's memory with two facts.
    static func renderCharacters(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        var mia = CharacterTemplates.make(CharacterTemplates.all[0])
        // Dummy portraits and album photos (flat colours), in the throwaway store.
        func dummy(_ name: String, in folder: URL, hue: CGFloat) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let img = NSImage(size: NSSize(width: 160, height: 200))
            img.lockFocus()
            NSColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 160, height: 200).fill()
            NSColor(hue: hue, saturation: 0.6, brightness: 0.6, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 45, y: 60, width: 70, height: 90)).fill()
            img.unlockFocus()
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: folder.appendingPathComponent(name))
            }
        }
        let portraitsDir = m.charactersModel.characterStore.portraitsFolder(mia.id)
        for (i, n) in ["portrait-a.png", "portrait-b.png", "portrait-c.png"].enumerated() {
            dummy(n, in: portraitsDir, hue: 0.05 + CGFloat(i) * 0.3)
        }
        mia.portraits = ["portrait-a.png", "portrait-b.png", "portrait-c.png"]
        mia.selectedPortrait = "portrait-b.png"
        mia.loras = [CharacterLoRA(lora: "detail-tweaker", strength: 0.6), CharacterLoRA(lora: "soft-light", strength: 1.1)]
        // Two dummy voice samples (a 2 s tone, 16-bit mono WAV), the second chosen.
        let voiceDir = m.charactersModel.characterStore.voiceFolder(mia.id)
        try? FileManager.default.createDirectory(at: voiceDir, withIntermediateDirectories: true)
        for (i, n) in ["voice-a.wav", "voice-b.wav"].enumerated() {
            let rate = 16_000, count = 2 * rate
            var wav = Data("RIFF".utf8)
            func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
            le(UInt32(36 + count * 2)); wav.append(contentsOf: Data("WAVEfmt ".utf8))
            le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16))
            wav.append(contentsOf: Data("data".utf8)); le(UInt32(count * 2))
            for s in 0..<count {
                let envelope = 0.5 + 0.5 * sin(Double(s) / Double(rate) * 6 + Double(i))
                le(Int16(sin(Double(s) * 2 * .pi * 220 / Double(rate)) * envelope * 12_000))
            }
            try? wav.write(to: voiceDir.appendingPathComponent(n))
        }
        mia.voiceSamples = ["voice-a.wav", "voice-b.wav"]
        mia.selectedVoiceSample = "voice-b.wav"
        m.characters = [mia, CharacterTemplates.make(CharacterTemplates.all[2])]
        await render(sheet(CharacterGallery().environment(m)), to: dir.appendingPathComponent("61-character-gallery.png"),
                     size: CGSize(width: 768, height: 648))
        // 61b: choosing a group chat's cast, one ticked.
        await render(sheet(CharacterGallery(group: [mia.id]).environment(m)),
                     to: dir.appendingPathComponent("61b-character-group-pick.png"), size: CGSize(width: 768, height: 648))
        // 61c: a group chat: both answer in turn, each with their name.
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
        var bad = CharacterTemplates.make(CharacterTemplates.all[1])
        bad.name = ""
        await render(sheet(CharacterEditor(edit: CharacterEdit(character: bad, isNew: true)).environment(m)),
                     to: dir.appendingPathComponent("62-character-editor.png"), size: CGSize(width: 608, height: 728))
        var tall = CharacterEditor(edit: CharacterEdit(character: mia, isNew: false))
        tall.height = 3300
        await render(sheet(tall.environment(m)),
                     to: dir.appendingPathComponent("62b-character-editor-saved.png"), size: CGSize(width: 608, height: 3350))
        // 62e. The Character LoRA section: 18 training pictures (coloured stand-ins), 16 picked.
        var training = TrainingSet()
        let trainFolder = m.charactersModel.characterStore.trainingFolder(mia.id)
        try? FileManager.default.createDirectory(at: trainFolder, withIntermediateDirectories: true)
        for i in 0..<18 {
            let file = "train-\(i).png"
            let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in
                NSColor(hue: CGFloat(i) / 18, saturation: 0.45, brightness: 0.85, alpha: 1).setFill()
                r.fill()
                return true
            }
            if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: trainFolder.appendingPathComponent(file))
            }
            training.pictures.append(.init(file: file, request: "r\(i)", picked: i < 16))
        }
        training.status = .ready
        training.family = .sdxl
        training.spentUSD = 0.06
        try? m.charactersModel.characterStore.saveTraining(training, for: mia.id)
        let trainee = mia
        await render(sheet(MGForm { CharacterTrainingSection(c: .constant(trainee)) }.frame(width: 560).environment(m)),
                     to: dir.appendingPathComponent("62e-character-training.png"), size: CGSize(width: 608, height: 640))
        // The cost sheets before its paid steps (no server in snapshots: the price-unknown note shows).
        await render(sheet(CostGateSheet(gate: CostGate(estimate: m.charactersModel.trainingPicturesCost(trainee, count: 40)) {})),
                     to: dir.appendingPathComponent("62f-training-pictures-cost.png"), size: CGSize(width: 568, height: 360))
        await render(sheet(CostGateSheet(gate: CostGate(estimate: m.charactersModel.trainingLoRACost(trainee, picked: 20)) {})),
                     to: dir.appendingPathComponent("62g-training-lora-cost.png"), size: CGSize(width: 568, height: 360))
        await render(sheet(CostGateSheet(gate: CostGate(estimate: m.charactersModel.trainingPicturesCost(trainee, count: 1, redraw: true)) {})),
                     to: dir.appendingPathComponent("62h-training-redraw-cost.png"), size: CGSize(width: 568, height: 360))
        try? FileManager.default.removeItem(at: trainFolder)
        // The memory sheet reads the store: a throwaway folder entry, removed after.
        var memory = CharacterMemory()
        memory.facts = [CharacterMemory.Fact(text: "Works nights as a nurse and hates mornings"),
                        CharacterMemory.Fact(text: "Has a dog called Biscuit")]
        memory.relationship.stage = .flirting
        memory.relationship.affection = 47
        memory.summary = "You met on a rainy Tuesday and talked about painting until closing time."
        memory.spentUSD = 0.04
        let albumDir = m.charactersModel.characterStore.albumFolder(mia.id)
        for i in 0..<5 {
            dummy("photo-\(i).png", in: albumDir, hue: 0.1 + CGFloat(i) * 0.17)
            memory.album.append(AlbumItem(file: "photo-\(i).png", kind: .photo, prompt: "selfie",
                                          date: Date(timeIntervalSinceNow: -Double(i) * 86_400)))
        }
        try? m.charactersModel.characterStore.saveMemory(memory, for: mia.id)
        await render(sheet(CharacterMemoryView(characterID: mia.id).environment(m)),
                     to: dir.appendingPathComponent("63-character-memory.png"), size: CGSize(width: 608, height: 728))
        // 64a–f: the creator's six steps on the template, with its portraits and voice samples (last: a closed
        // creator discards an unsaved character's folder).
        for (i, letter) in ["a", "b", "c", "d", "e", "f"].enumerated() {
            await render(sheet(CharacterCreator(edit: CharacterEdit(character: mia, isNew: true), step: i).environment(m)),
                         to: dir.appendingPathComponent("64\(letter)-character-creator-\(CharacterCreator.steps[i].lowercased()).png"),
                         size: CGSize(width: 688, height: 708))
        }
        // 64g/h: every look option (photo tiles, color swatches, hints) for a woman and for a man, at full height; 64i:
        // the habits icons.
        for (letter, gender) in [("g", "woman"), ("h", "man")] {
            var who = mia
            who.gender = gender
            who.traits = ["hairStyle": ["long-wavy"], "hairColor": ["auburn"], "body": ["athletic"], "butt": ["round"]]
            await render(sheet(VStack(alignment: .leading, spacing: 4) {
                TraitGroupView(group: .look, c: .constant(who))
            }.padding(20).frame(width: 640, alignment: .topLeading).background(MG.windowBackground).environment(m)),
                         to: dir.appendingPathComponent("64\(letter)-character-look-options-\(gender).png"),
                         size: CGSize(width: 688, height: gender == "woman" ? 2000 : 1750))
        }
        await render(sheet(VStack(alignment: .leading, spacing: 4) {
            TraitGroupView(group: .basics, c: .constant(mia))
            TraitGroupView(group: .habits, c: .constant(mia))
        }.padding(20).frame(width: 640, alignment: .topLeading).background(MG.windowBackground).environment(m)),
                     to: dir.appendingPathComponent("64i-character-basics-habits-options.png"),
                     size: CGSize(width: 688, height: 700))
        m.charactersModel.characterStore.delete(mia.id, useTrash: false)
    }

    /// 51: a coding chat: an edit's diff card, a finished command, and a write waiting for permission.
    static func renderCodingChat(to dir: URL) async {
        let (m, _) = codingChatModel()
        await render(m, to: dir.appendingPathComponent("51-coding-chat.png"))
    }

    /// 59: the same chat with the Changes pane open: files, a diff, the commit box, and the branch and pull request chips.
    static func renderGitChanges(to dir: URL) async {
        let (m, doc) = codingChatModel()
        let diff = doc.transcript.turns.first { $0.toolCallID == "c1" }?.toolDetail ?? ""
        let files = [GitChange(path: "Sources/todo/List.swift", kind: .modified, added: 6, removed: 1),
                     GitChange(path: "Tests/todoTests/ListJSONTests.swift", kind: .untracked, added: 6, removed: 0),
                     GitChange(path: "README.md", kind: .modified, added: 2, removed: 0)]
        doc.git = GitState(
            root: URL(fileURLWithPath: "/Users/me/Projects/todo-cli"),
            status: GitStatus(branch: "json-flag", head: "a1b2c3d", upstream: "origin/json-flag", ahead: 0, behind: 0, files: files),
            base: "main", baseChanges: files, aheadOfBase: 2, ghReady: true,
            pr: PRInfo(number: 16, url: "https://github.com/me/todo-cli/pull/16", title: "Add a --json flag", state: "OPEN",
                       draft: false, review: nil, passed: 3, failed: 0, pending: 1, mergeState: nil))
        doc.changesOpen = true
        doc.selectedChange = "Sources/todo/List.swift"
        doc.diffCache["uncommitted|Sources/todo/List.swift"] = diff
        doc.commitDraft = "Add a --json flag to list"
        await render(m, to: dir.appendingPathComponent("59-git-changes.png"))
    }

    /// 61: the same chat after the agent started a flow: its run card in the transcript, and the panel open on the run
    /// (two review agents done, three verify agents running / done / failed, an edit agent queued with its branch).
    static func renderFlowPanel(to dir: URL) async {
        let (m, doc) = codingChatModel()
        doc.permission = nil
        doc.liveTurnID = nil
        doc.todos = []
        if let c3 = doc.transcript.turns.first(where: { $0.toolCallID == "c3" }) {
            doc.transcript.update(c3.id) { $0.toolStatus = "done"; $0.text = "Created Tests/todoTests/ListJSONTests.swift." }
        }
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        var a = ChatTurn(role: .assistant, text: "The change builds. This is a good moment for a review pass, so I'm starting the review flow:", model: key.modelID)
        a.toolCalls = [ToolCall(id: "f1", name: "flow", arguments: "{}")]
        doc.transcript.append(a)
        var r = ChatTurn(role: .tool, text: "Flow “review-changes” started (run snap0001). It runs in the background.", toolCallID: "f1")
        r.toolTitle = "Flow: review-changes"
        r.toolStatus = "done"
        doc.transcript.append(r)

        let now = Date()
        var run = FlowRun(id: "snap0001", chatID: doc.id,
                          meta: FlowMeta(name: "review-changes", description: "Review the working tree, verify each finding, fix the real ones.",
                                         phases: ["Review", "Verify", "Fix"]),
                          script: "export const meta = {}", maxAgents: 30, concurrency: 4)
        run.startedAt = now.addingTimeInterval(-134)
        run.currentPhase = "Verify"
        func agent(_ id: String, _ label: String, _ phase: String, _ status: FlowAgentStatus, mode: FlowAgentMode = .read,
                   started: Double, ended: Double? = nil, tokens: (Int, Int) = (0, 0), steps: [String] = []) -> FlowAgentRecord {
            var rec = FlowAgentRecord(spec: FlowAgentSpec(id: id, label: label, phase: phase, prompt: label, mode: mode),
                                      startedAt: now.addingTimeInterval(-started))
            rec.status = status
            rec.steps = steps
            rec.endedAt = ended.map { now.addingTimeInterval(-$0) }
            rec.usage = FlowUsage(promptTokens: tokens.0, completionTokens: tokens.1, seconds: 20, costUSD: 0.03, usdPerSecond: 0.0031)
            return rec
        }
        var r1 = agent("a1", "Review: correctness", "Review", .done, started: 130, ended: 82, tokens: (41_200, 3_100),
                       steps: ["Read Sources/todo/List.swift", "Read Tests/todoTests/ListJSONTests.swift"])
        r1.text = "Two findings: the encoder isn't configured for stable key order, and an empty list prints `null` instead of `[]`."
        var r2 = agent("a2", "Review: tests and docs", "Review", .done, started: 130, ended: 90, tokens: (28_700, 2_400),
                       steps: ["Read README.md", "Search --json"])
        r2.text = "The README doesn't mention --json."
        var v1 = agent("a3", "Verify: empty list prints null", "Verify", .running, started: 70, tokens: (12_300, 640),
                       steps: ["Read Sources/todo/List.swift", "Run swift run todo list --json"])
        v1.usage.completionTokens = 640
        var v2 = agent("a4", "Verify: unstable key order", "Verify", .done, started: 70, ended: 41, tokens: (18_900, 1_050),
                       steps: ["Read Sources/todo/List.swift"])
        v2.json = .object(["real": .bool(true), "reason": .string("JSONEncoder isn't given .sortedKeys, so output differs between runs.")])
        var v3 = agent("a5", "Verify: README gap", "Verify", .failed, started: 70, ended: 52, tokens: (9_800, 210),
                       steps: ["Read README.md"])
        v3.error = "the reply didn't match the schema: no JSON found"
        var f1 = agent("a6", "Fix: sorted keys", "Fix", .running, mode: .edit, started: 20, tokens: (3_100, 90),
                       steps: ["Run git status"])
        f1.branch = "aistudio/flow-snap0001-fix-sorted-keys"
        run.agents = [r1, r2, v1, v2, v3, f1]
        run.logs = ["2 findings to verify", "verifying…"]
        let controller = FlowController(run: run, chatID: doc.id, readOnly: true)
        FlowRegistry.controllers["snap0001"] = controller
        doc.flowRunByCall["f1"] = "snap0001"
        doc.flowPanelRunID = "snap0001"
        doc.sidePanel = .flow
        controller.expandedAgent = "a5"
        await render(m, to: dir.appendingPathComponent("61-flow-panel.png"))
    }

    static func codingChatModel() -> (AppModel, ChatDocument) {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        var t = ChatTranscript(title: "Add a --json flag", serverID: key.serverID, modelID: key.modelID)
        t.projectPath = "/Users/me/Projects/todo-cli"
        t.permissionMode = "ask"
        t.allowCommands = ["swift build"]
        t.append(ChatTurn(role: .user, text: "Add a --json flag to the list command and make sure it builds."))
        let edit = ToolCall(id: "c1", name: "edit_file", arguments: "{}")
        let build = ToolCall(id: "c2", name: "run_command", arguments: "{}")
        var a1 = ChatTurn(role: .assistant, text: "I'll add the flag to `List` and print JSON when it's set.", model: key.modelID)
        a1.reasoning = "List is in Sources/todo/List.swift; add @Flag json, branch in run()."
        a1.thinkingSeconds = 3
        a1.toolCalls = [edit, build]
        t.append(a1)
        var r1 = ChatTurn(role: .tool, text: "Edited Sources/todo/List.swift (+6 −1).", toolCallID: "c1")
        r1.toolTitle = "Edit Sources/todo/List.swift"
        r1.toolStatus = "done"
        r1.toolDetail = "@@ -12,5 +12,10 @@\n struct List: ParsableCommand {\n+    @Flag(help: \"Print JSON instead of a table.\")\n+    var json = false\n+\n     func run() throws {\n-        print(table(items))\n+        if json {\n+            print(try String(decoding: JSONEncoder().encode(items), as: UTF8.self))\n+        } else { print(table(items)) }\n     }"
        t.append(r1)
        var r2 = ChatTurn(role: .tool, text: "exit status 0\nBuilding for debugging...\nBuild complete! (4.21s)", toolCallID: "c2")
        r2.toolTitle = "Run swift build"
        r2.toolStatus = "done"
        r2.toolDetail = "swift build"
        t.append(r2)
        let write = ToolCall(id: "c3", name: "write_file", arguments: "{}")
        var a2 = ChatTurn(role: .assistant, text: "It builds. Adding a test for the JSON output:", model: key.modelID)
        a2.toolCalls = [write]
        t.append(a2)
        var r3 = ChatTurn(role: .tool, text: "", toolCallID: "c3")
        r3.toolTitle = "Create Tests/todoTests/ListJSONTests.swift"
        r3.toolStatus = "running"
        r3.toolDetail = "@@ -0,0 +1,6 @@\n+import XCTest\n+@testable import todo\n+\n+final class ListJSONTests: XCTestCase {\n+    func testJSON() throws { … }\n+}"
        t.append(r3)
        let doc = ChatDocument(transcript: t)
        doc.liveTurnID = a2.id
        var preview = ToolPreview(kind: .diff, title: "Create Tests/todoTests/ListJSONTests.swift", detail: r3.toolDetail,
                                  paths: [URL(fileURLWithPath: "/Users/me/Projects/todo-cli/Tests/todoTests/ListJSONTests.swift")])
        preview.added = 6
        doc.permission = PermissionRequest(call: write, preview: preview, effect: .edit, inProject: true)
        doc.todos = [.init(content: "Add the --json flag", status: "completed"), .init(content: "Build", status: "completed"),
                     .init(content: "Add a test", status: "in_progress")]
        m.chats = [doc]
        m.activeChatID = doc.id
        var ready = LLMStatus(state: "ready", phase: "Ready", progress: 1)
        ready.gpu = "H200"
        ready.count = 2
        ready.costUSD = 1.12
        m.llm.statuses[key] = ready
        panel(.chats)
        return (m, doc)
    }

    /// 57: the graph helper docked on a workflow tab, after a reply that added an upscale (its cards and Undo bar).
    static func renderGraphHelper(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        let wf = m.active
        let before = wf.graph
        if let r = try? GraphOps.apply([
            .add(id: "upscale", type: "ImageScale", title: nil, inputs: ["image": .link(node: "decode", output: "image"),
                                                                         "factor": .value(.double(2))]),
            .connect(from: "upscale", output: "image", to: "save", input: "image"),
        ], to: before, schemas: { m.registry.schema($0) }, size: { n in
            m.registry.schema(n.type).map { NodeLayout.frame(n, $0).size } ?? CGSize(width: 250, height: 160)
        }) {
            wf.graph = r.graph
        }
        var t = ChatTranscript(title: "Helper: Untitled", serverID: key.serverID, modelID: key.modelID)
        t.graphHelper = true
        t.permissionMode = "ask"
        t.append(ChatTurn(role: .user, text: "Add an upscale before Save, 2×."))
        let read = ToolCall(id: "g1", name: "get_graph", arguments: "{}")
        let edit = ToolCall(id: "g2", name: "edit_graph", arguments: "{}")
        var a1 = ChatTurn(role: .assistant, text: "", model: key.modelID)
        a1.reasoning = "VAE Decode feeds Save Image directly; put a Scale Image (factor 2) between them."
        a1.thinkingSeconds = 2
        a1.toolCalls = [read, edit]
        t.append(a1)
        var r1 = ChatTurn(role: .tool, text: "Workflow “Untitled” …", toolCallID: "g1")
        r1.toolTitle = "Read the workflow"
        r1.toolStatus = "done"
        t.append(r1)
        var r2 = ChatTurn(role: .tool, text: "added upscale (ImageScale)\nconnected upscale.image → save.image\nThe workflow is valid.",
                          toolCallID: "g2")
        r2.toolTitle = "Edit the workflow (2 changes)"
        r2.toolStatus = "done"
        r2.toolDetail = "add upscale (ImageScale): factor, image\nconnect upscale.image → save.image"
        t.append(r2)
        t.append(ChatTurn(role: .assistant, text: "Added **Scale Image** (factor 2) between VAE Decode and Save Image, so saved images are upscaled 2×. Generate to try it.",
                          model: key.modelID))
        let chat = ChatDocument(transcript: t)
        chat.workflowID = wf.id
        chat.lastHelperEdit = (before, wf.graph, ["added upscale (ImageScale)", "connected upscale.image → save.image"])
        wf.helperChatID = chat.id
        wf.selection = ["upscale"]
        m.helperChats = [chat]
        m.showHelper = true
        var ready = LLMStatus(state: "ready", phase: "Ready", progress: 1)
        ready.gpu = "H200"
        ready.count = 2
        m.llm.statuses[key] = ready
        panel(nil)
        await render(m, to: dir.appendingPathComponent("57-graph-helper.png"))
        m.showHelper = false
    }

    /// 81–82: a prompt chat. A request answered with a checklist, a draft (its picture on the folded line) and a
    /// verdict; the next request's draft waiting on its cost card (81); then the tries bar opened (82).
    static func renderPromptChat(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-27b-abliterated-nvfp4")
        var t = ChatTranscript(title: "A red fox in the snow", serverID: key.serverID, modelID: key.modelID)
        t.promptChat = true
        t.promptAspect = "landscape"
        t.permissionMode = "acceptEdits"
        let doc = ChatDocument(transcript: t)
        let folder = m.chatsModel.chatStore.filesFolder(doc.id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func picture(_ name: String, hue: Double, dusk: Bool) -> String {
            let img = NSImage(size: NSSize(width: 480, height: 300))
            img.lockFocus()
            NSColor(hue: dusk ? 0.65 : 0.58, saturation: dusk ? 0.35 : 0.12, brightness: dusk ? 0.55 : 0.95, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 480, height: 300).fill()
            NSColor(white: 0.97, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 480, height: 90).fill()
            NSColor(hue: hue, saturation: 0.8, brightness: 0.8, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 170, y: 80, width: 150, height: 70)).fill()
            NSBezierPath(ovalIn: NSRect(x: 290, y: 120, width: 60, height: 50)).fill()
            NSBezierPath(rect: NSRect(x: 190, y: 50, width: 12, height: 40)).fill()
            NSBezierPath(rect: NSRect(x: 280, y: 50, width: 12, height: 40)).fill()
            img.unlockFocus()
            let url = folder.appendingPathComponent(name)
            if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [:]) {
                try? png.write(to: url)
            }
            return url.path
        }
        let first = picture("try1.jpg", hue: 0.05, dusk: false)
        doc.transcript.append(ChatTurn(role: .user, text: "A red fox in the snow at dawn, whole body in frame"))
        var a1 = ChatTurn(role: .assistant, text: "", model: key.modelID)
        a1.toolCalls = [ToolCall(id: "p1", name: "set_checklist", arguments: "{}"),
                        ToolCall(id: "p2", name: "draft", arguments: #"{"model":"sdxl"}"#),
                        ToolCall(id: "p3", name: "verdict", arguments: #"{"attempt":1}"#)]
        doc.transcript.append(a1)
        var r1 = ChatTurn(role: .tool, text: "Checklist set: 4 items.", toolCallID: "p1")
        r1.toolTitle = "Setting the checklist"; r1.toolStatus = "done"
        doc.transcript.append(r1)
        var r2 = ChatTurn(role: .tool, text: "Try 1: seed 1099, $0.01, saved as …", toolCallID: "p2")
        r2.toolTitle = "Drafting on sdxl"; r2.toolStatus = "done"; r2.images = ["try1.jpg"]
        doc.transcript.append(r2)
        var r3 = ChatTurn(role: .tool, text: "Try 1 passes.", toolCallID: "p3")
        r3.toolTitle = "Judging try 1"; r3.toolStatus = "done"
        doc.transcript.append(r3)
        doc.transcript.append(ChatTurn(role: .assistant, text: "Try 1 passes: one fox, whole body on the snow, low dawn light from the left. Want it at dusk, closer, or animated?",
                                       model: key.modelID))
        doc.transcript.append(ChatTurn(role: .user, text: "Make it dusk"))
        var a2 = ChatTurn(role: .assistant, text: "", model: key.modelID)
        a2.toolCalls = [ToolCall(id: "p4", name: "draft", arguments: #"{"model":"sdxl"}"#)]
        doc.transcript.append(a2)
        var r4 = ChatTurn(role: .tool, text: "", toolCallID: "p4")
        r4.toolTitle = "Drafting on sdxl"; r4.toolStatus = "running"
        doc.transcript.append(r4)
        doc.liveTurnID = a2.id
        let t1 = EngineTry(n: 1, model: .sdxl, prompt: "photo of a red fox standing in deep snow, whole body, dawn light, pine forest behind",
                           negative: "blurry, cartoon", seed: 1099, aspect: .landscape, file: first, costUSD: 0.012, seconds: 16)
        var t2 = t1
        t2.n = 2
        t2.prompt = "photo of a red fox standing in deep snow at dusk, whole body, blue hour, pine forest behind"
        t2.file = picture("try2.jpg", hue: 0.05, dusk: true)
        let state = PromptChatState(checklist: ["one fox", "whole body in frame", "snow on the ground", "dawn light"],
                                    tries: [t1, t2],
                                    verdicts: [EngineVerdict(attempt: 1, pass: true), EngineVerdict(attempt: 2, pass: true)], gpuUSD: 0.024)
        let record = PromptEngineRecord()
        record.checklist = state.checklist
        record.tries = [t1]
        record.verdicts = [state.verdicts[0]]
        record.gpuUSD = 0.012
        record.status = "Try 2: waiting for the cost sheet"
        doc.promptRecord = record
        doc.costGate = CostGate(estimate: CostEstimate(title: "Draft try 2 on SDXL",
                                                       lines: [CostEstimate.Line(label: "SDXL picture", count: 1, gpu: "L40S", seconds: 9, usd: 0.012)],
                                                       notes: ["The prompt engine's try 2. Billing is per GPU second; the GPU stays up a little after the job."]),
                                run: {})
        m.chats = [doc]
        m.activeChatID = doc.id
        var ready = LLMStatus(state: "ready", phase: "Ready", progress: 1)
        ready.gpu = "H100"
        ready.count = 1
        m.llm.statuses[key] = ready
        panel(.chats)
        await render(m, to: dir.appendingPathComponent("81-prompt-chat.png"))
        // The second draft done: the bar opened on both tries.
        doc.costGate = nil
        doc.liveTurnID = nil
        doc.promptRecord = nil
        doc.transcript.update(r4.id) { $0.toolStatus = "done"; $0.text = "Try 2: seed 1099, $0.01"; $0.images = ["try2.jpg"] }
        doc.savePromptRecord({ let r = PromptEngineRecord(); r.checklist = state.checklist; r.tries = state.tries
                               r.verdicts = state.verdicts; r.gpuUSD = state.gpuUSD; return r }())
        PromptChatBar.openForSnapshot = true
        defer { PromptChatBar.openForSnapshot = false }
        await render(m, to: dir.appendingPathComponent("82-prompt-chat-tries.png"))

        // 83: an engine chat docked beside Cloud SDXL (Engine Chat… in its inspector): Use in Node on its tries.
        guard let preset = m.preset(id: "cloud-sdxl") else { print("no cloud-sdxl preset"); return }
        let tab = m.openPreset(preset)
        m.chats = []
        m.activeChatID = nil
        doc.transcript.promptModel = PromptModel.sdxl.rawValue
        doc.transcript.title = "Prompt: Cloud SDXL"
        doc.workflowID = tab.id
        doc.promptTarget = PromptBuilderTarget(id: "cloud", model: .sdxl, takesNegative: true, loraFamily: "sdxl")
        m.helperChats = [doc]
        m.promptDock = doc
        m.selection = ["cloud"]
        panel(nil)
        await render(m, to: dir.appendingPathComponent("83-prompt-chat-docked.png"))
        m.promptDock = nil
    }

    /// 58: an installed model's settings sheet: GPUs, context, the start-up options and its last cold start.
    static func renderLLMSettings(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3-30b")
        let listing = #"{"installs":{},"models":[{"id":"qwen3-30b","name":"Qwen3-30B-A3B","repo":"Qwen/Qwen3-30B-A3B-FP8","gpu":"H100","count":1,"context":65536,"engine":"vllm","loadFormat":"processed","snapshot":false,"mtpLayers":1,"installed":true}]}"#
        let plan = #"{"context":65536,"recommended":{"gpu":"H100","count":1,"fits":true,"usdPerHour":3.95,"maxContext":131072},"options":[{"gpu":"H100","count":1,"fits":true,"usdPerHour":3.95,"maxContext":131072},{"gpu":"H200","count":1,"fits":true,"usdPerHour":4.54,"maxContext":262144},{"gpu":"L40S","count":2,"fits":true,"usdPerHour":3.9,"maxContext":49152}],"current":{"gpu":"H100","count":1,"context":65536}}"#
        let status = #"{"state":"cold","coldStart":{"typicalSeconds":104,"count":4,"last":{"seconds":98.6,"waitSeconds":11,"how":"cold","loadFormat":"processed","phases":[{"name":"Waiting for a GPU","seconds":11},{"name":"Starting container","seconds":6.2},{"name":"Starting engine","seconds":9.8},{"name":"Loading weights","seconds":38.5},{"name":"Compiling","seconds":21.4},{"name":"Capturing CUDA graphs","seconds":11.7}]}}}"#
        guard let l = try? JSONDecoder().decode(LLMListing.self, from: Data(listing.utf8)),
              let p = try? JSONDecoder().decode(LLMPlan.self, from: Data(plan.utf8)),
              let st = try? JSONDecoder().decode(LLMStatus.self, from: Data(status.utf8)) else { return }
        m.llm.listings[key.serverID] = l
        m.llm.statuses[key] = st
        panel(nil)
        m.llmSettingsRequest = LLMSettingsRequest(key: key, preview: p)
        await render(m, to: dir.appendingPathComponent("58-llm-settings.png"))
        m.llmSettingsRequest = nil
    }

    /// 60: the settings sheet with a 1M-token model: the context is chosen first and the GPUs follow (1M: 2× H200,
    /// 1× H200 too small; 256k: 1× H200).
    static func renderLLMContext(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        let listing = #"{"installs":{},"models":[{"id":"qwen3.8-flash-next","name":"Qwen3.8-Flash-Next","repo":"Qwen/Qwen3.8-Flash-Next","gpu":"H200","count":2,"context":1048576,"engine":"vllm","loadFormat":"auto","snapshot":false,"installed":true}]}"#
        let options = #"[{"gpu":"H200","count":1,"fits":true,"usdPerHour":3.96,"maxContext":262144,"kvTokens":262144},{"gpu":"H200","count":2,"fits":true,"usdPerHour":7.92,"maxContext":1048576,"kvTokens":1200000},{"gpu":"H200","count":4,"fits":true,"usdPerHour":15.84,"maxContext":1048576,"kvTokens":3000000}]"#
        func plan(_ context: Int, _ recommended: String, _ cur: (Int, Int)) -> LLMPlan? {
            let json = #"{"context":\#(context),"nativeContext":1048576,"recommended":\#(recommended),"options":\#(options),"current":{"gpu":"H200","count":\#(cur.0),"context":\#(cur.1)}}"#
            return try? JSONDecoder().decode(LLMPlan.self, from: Data(json.utf8))
        }
        let two = #"{"gpu":"H200","count":2,"fits":true,"usdPerHour":7.92,"maxContext":1048576,"kvTokens":1200000}"#
        let one = #"{"gpu":"H200","count":1,"fits":true,"usdPerHour":3.96,"maxContext":262144,"kvTokens":262144}"#
        guard let l = try? JSONDecoder().decode(LLMListing.self, from: Data(listing.utf8)),
              let big = plan(1_048_576, two, (2, 1_048_576)), let small = plan(262_144, one, (1, 262_144)) else { return }
        m.llm.listings[key.serverID] = l
        panel(nil)
        m.llmSettingsRequest = LLMSettingsRequest(key: key, preview: big)
        await render(m, to: dir.appendingPathComponent("60-llm-context-1m.png"))
        m.llmSettingsRequest = nil
        let m2 = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        m2.llm.listings[key.serverID] = l
        m2.llmSettingsRequest = LLMSettingsRequest(key: key, preview: small)
        await render(m2, to: dir.appendingPathComponent("60-llm-context-256k.png"))
        m2.llmSettingsRequest = nil
    }

    /// 50: a chat tab mid-conversation (thinking, Markdown, code, stats), the Chats panel open.
    static func renderChat(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        var t = ChatTranscript(title: "Add a --json flag to the CLI", serverID: key.serverID, modelID: key.modelID)
        t.append(ChatTurn(role: .user, text: "How do I add a --json flag to the CLI's list command?",
                          files: [ChatFile(name: "CLI.swift", text: "struct List: ParsableCommand {}")]))
        let first = ChatTurn(role: .assistant, text: "Use a flag.", model: key.modelID)
        t.append(first)
        var answer = ChatTurn(role: .assistant, text: """
            Add a flag to the command and branch on it when printing:

            ```swift
            @Flag(help: "Print JSON instead of a table.")
            var json = false
            ```

            Then, in `run()`:

            1. Build the rows as before.
            2. If `json` is set, encode them with `JSONEncoder` and print the string.
            3. Otherwise print the **table**.

            | Flag | Output |
            |---|---|
            | none | table |
            | `--json` | JSON |
            """, reasoning: "The user wants a flag. ArgumentParser's @Flag is the way; keep the table as the default.",
                              model: key.modelID)
        answer.thinkingSeconds = 4
        answer.stats = RequestStats(seconds: 6.2, ttftMs: 410, tokPerSec: 142, completionTokens: 512, costUSD: 0.0156)
        t.branch(from: first.id, with: answer)
        t.append(ChatTurn(role: .user, text: "And for the remote command?"))
        let doc = ChatDocument(transcript: t)
        doc.transcript.append(ChatTurn(role: .assistant, text: "", reasoning: "Same pattern: the remote command", model: key.modelID))
        doc.liveTurnID = doc.transcript.turns.last?.id
        m.chats = [doc]
        m.activeChatID = doc.id
        var ready = LLMStatus(state: "ready", phase: "Ready", progress: 1)
        ready.gpu = "H200"
        ready.count = 2
        ready.costUSD = 0.42
        ready.usdPerSecond = 0.002522
        m.llm.statuses[key] = ready
        panel(.chats)
        await render(m, to: dir.appendingPathComponent("50-chat.png"))
    }

    /// 52–53: the chat tools. An open question card (with a reply quote in the composer); then answered: the card
    /// folded to its summary, a widget, a quoted message, follow-up chips.
    static func renderInteractiveChat(to dir: URL) async {
        let m = makeModel(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("outputs"))
        let key = LLMKey(serverID: "snapshot", modelID: "qwen3.8-flash-next")
        let questions: [String: Any] = ["questions": [[
            "question": "Which database should the app use?", "header": "Database",
            "options": [["label": "SQLite (Recommended)", "description": "One file next to the app, no server to run"],
                        ["label": "Postgres", "description": "A server: more to set up, scales further"],
                        ["label": "Core Data", "description": "Apple's object graph on top of SQLite"]],
        ], [
            "question": "What should sync?", "header": "Sync", "multiSelect": true,
            "options": [["label": "Projects"], ["label": "Settings"], ["label": "Outputs"]],
        ]]]
        let askJSON = String(decoding: try! JSONSerialization.data(withJSONObject: questions), as: UTF8.self)
        var t = ChatTranscript(title: "Plan the storage", serverID: key.serverID, modelID: key.modelID)
        t.append(ChatTurn(role: .user, text: "Plan how the app should store its projects."))
        let asking = ChatTurn(role: .assistant, text: "A couple of choices are yours before I plan it:",
                              toolCalls: [ToolCall(id: "q1", name: "ask_user", arguments: askJSON)], model: key.modelID)
        t.append(asking)
        var card = ChatTurn(role: .tool, text: "", toolCallID: "q1")
        card.toolStatus = "running"
        t.append(card)
        let doc = ChatDocument(transcript: t)
        doc.liveTurnID = asking.id
        doc.question = PendingQuestion(callID: "q1", questions: (try? UserQuestion.parse(ToolArgs(json: askJSON))) ?? [])
        doc.replyTo = ChatQuote(turnID: nil, role: .assistant, text: "One file next to the app, no server to run")
        m.chats = [doc]
        m.activeChatID = doc.id
        var ready = LLMStatus(state: "ready", phase: "Ready", progress: 1)
        ready.gpu = "B200"
        ready.count = 1
        m.llm.statuses[key] = ready
        panel(.chats)
        await render(m, to: dir.appendingPathComponent("52-chat-question.png"))

        // Answered.
        doc.question = nil
        doc.replyTo = nil
        doc.liveTurnID = nil
        doc.transcript.update(card.id) {
            $0.toolStatus = "done"
            $0.text = "The user answered:\nDatabase: SQLite (Recommended)\nSync: Projects, Settings"
            $0.toolDetail = "Database: SQLite (Recommended)\nSync: Projects, Settings"
        }
        let html = "<label>Rows <input type=range value=40></label><div style='height:80px;background:var(--mg-fill)'></div>"
        let widgetArgs = String(decoding: try! JSONSerialization.data(withJSONObject: ["title": "Database size", "html": html]),
                                as: UTF8.self)
        let plan = ChatTurn(role: .assistant, text: """
            SQLite it is. Projects and settings go in one database file in the library folder; outputs stay files.

            Here's how big it gets as projects grow:
            """, toolCalls: [ToolCall(id: "w1", name: "show_widget", arguments: widgetArgs)], model: key.modelID)
        doc.transcript.append(plan)
        var shown = ChatTurn(role: .tool, text: "Shown.", toolCallID: "w1")
        shown.toolStatus = "done"
        doc.transcript.append(shown)
        var reply = ChatTurn(role: .user, text: "Why not keep outputs in it too?")
        reply.quote = ChatQuote(turnID: plan.id, role: .assistant, text: "outputs stay files")
        doc.transcript.append(reply)
        var why = ChatTurn(role: .assistant, text: "Images and videos are large: as files they stream, and Finder can see them.",
                           model: key.modelID)
        why.followUps = ["How big can the database get?", "Show the schema", "What about backups?"]
        doc.transcript.append(why)
        await render(m, to: dir.appendingPathComponent("53-chat-answered.png"))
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
        let node = nodeMenuItems(NodeMenu(toggleCollapse: {}, copy: {}, duplicate: {}, arrange: {}, align: { _ in },
                                          alignCount: 3, group: {}, collapse: {}, delete: {}))
        let align = MGMenuItem.alignItems(count: 3) { _ in }
        await render(onCanvas(HStack(alignment: .top, spacing: -6) {
            menu(node, highlighted: 5)
            menu(align, highlighted: 1).padding(.top, 5 + 22 * 5)
        }), to: dir.appendingPathComponent("41-context-menu.png"), size: CGSize(width: 620, height: 380))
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

    /// 31–40: the graph editor on the inpaint preset with Outpaint and Hi-res added: before and after Arrange, each
    /// wire style, hidden and shown model wires, collapsed nodes, zoomed out with the minimap, the wire-drop palette.
    static func renderEditor(_ model: AppModel, _ doc: WorkflowDocument, to dir: URL) async {
        let d = AppDefaults.shared
        d.set(WireStyle.rightAngle.rawValue, forKey: "wireStyle")
        d.set(false, forKey: "showModelWires")
        d.set(true, forKey: "showMinimap")
        panel(nil)
        model.showResultsPane = false
        model.selection = []
        doc.viewport = nil
        await render(model, to: dir.appendingPathComponent("31-editor-spliced.png"))
        model.arrange(selectionOnly: false, undoManager: nil)
        doc.viewport = nil
        await render(model, to: dir.appendingPathComponent("32-editor-arranged.png"))
        for style in [WireStyle.curved, .straight] {
            d.set(style.rawValue, forKey: "wireStyle")
            await render(model, to: dir.appendingPathComponent("\(style == .curved ? 33 : 34)-wires-\(style.rawValue).png"))
        }
        d.set(WireStyle.rightAngle.rawValue, forKey: "wireStyle")
        if let loader = model.firstNode(ofType: "LoadModel") { model.selection = [loader.id] }
        await render(model, to: dir.appendingPathComponent("35-model-selected.png"))
        if let sampler = model.firstNode(ofType: "Sampler") { model.selection = [sampler.id] }
        d.set(true, forKey: "showModelWires")
        await render(model, to: dir.appendingPathComponent("36-model-wires-shown-path.png"))
        d.set(false, forKey: "showModelWires")
        model.selection = []
        let collapse = model.graph.nodes.filter { ["LoadModel", "EmptyLatent", "TextEncode", "FeatherMask"].contains($0.type) }.map(\.id)
        model.toggleCollapsed(Set(collapse), undoManager: nil)
        await render(model, to: dir.appendingPathComponent("37-collapsed.png"))
        model.toggleCollapsed(Set(collapse), undoManager: nil)
        // Zoomed in on the left of the graph so the rest is off screen (minimap shows), then far out.
        for (n, z) in [(38, 0.5), (39, 0.3)] as [(Int, CGFloat)] {
            doc.viewport = (z, CGSize(width: 40, height: 60))
            await render(model, to: dir.appendingPathComponent("\(n)-zoom-\(Int(z * 100)).png"))
        }
        doc.viewport = nil
        model.showResultsPane = true
        if let sampler = model.firstNode(ofType: "Sampler") {
            let wire = AppModel.PendingWire(node: sampler.id, socket: "latent", type: .latent, fromOutput: true,
                                            point: GraphPoint(x: 0, y: 0))
            await render(sheet(NodePalette(wire: wire) { _ in }.environment(model)), to: dir.appendingPathComponent("40-wire-palette.png"),
                         size: CGSize(width: 480, height: 420))
        }

        // 49. The Servers panel with this tab sent to a server (nothing listens there, so it shows offline; the public
        // plain-http one is never contacted and shows its warning); 50. the editor.
        let studio = ServerConnection(name: "Studio Mac", baseURL: "http://127.0.0.1:9")
        let rented = ServerConnection(name: "Rented Mac", baseURL: "http://203.0.113.7:8188")
        model.connections.save(studio, token: "snapshot")
        model.connections.save(rented, token: "snapshot")
        model.active.backendID = studio.id
        panel(.servers)
        await model.connections.test(studio.id)
        await render(model, to: dir.appendingPathComponent("49-servers.png"))
        await render(sheet(ServerEditor(connection: rented).environment(model)), to: dir.appendingPathComponent("50-server-editor.png"),
                     size: CGSize(width: 500, height: 360))
        model.active.backendID = BackendID.local
        for c in [studio, rented] { model.connections.remove(c.id) }

        // 51. A GPU server in the Servers panel (a Modal deployment with Wan installed, FLUX not yet); 52. adding one;
        // 53. a Cloud GPU preset with its node selected (the inspector's server picker), after a run.
        let gpu = ServerConnection(name: "Modal", kind: .gpu, baseURL: "https://you--aistudio-gpu-api.modal.run")
        model.connections.save(gpu, token: "snapshot")
        model.connections.save(studio, token: "snapshot")
        model.connections.checksOnAppear = false
        let info = try? JSONDecoder().decode(GPUServerInfo.self, from: Data("""
            {"server":"aistudio-gpu","version":"0.1.0","api":1,"runner":"modal","idleSeconds":120,"tasks":[
             {"id":"wan22-t2v","title":"Wan 2.2 Text to Video","kind":"video","gpu":"H100","pricePerSecond":0.001097,"installed":true,"inputs":[]},
             {"id":"wan22-i2v","title":"Wan 2.2 Image to Video","kind":"video","gpu":"H100","pricePerSecond":0.001097,"installed":true,"inputs":["image"]},
             {"id":"wan22-s2v","title":"Wan 2.2 Speech to Video","kind":"video","gpu":"H100","pricePerSecond":0.001097,"installed":false,"inputs":["image","audio"]},
             {"id":"flux1-dev","title":"FLUX.1 dev","kind":"image","gpu":"L40S","pricePerSecond":0.000542,"installed":false,"inputs":[]},
             {"id":"ace-step-xl","title":"ACE-Step 1.5 XL music","kind":"audio","gpu":"L40S","pricePerSecond":0.000542,"installed":true,"inputs":[]},
             {"id":"stable-audio-3","title":"Stable Audio 3 sound","kind":"audio","gpu":"L40S","pricePerSecond":0.000542,"installed":true,"inputs":[]},
             {"id":"qwen3-tts","title":"Qwen3-TTS speech","kind":"audio","gpu":"L40S","pricePerSecond":0.000542,"installed":true,"inputs":[],"optionalInputs":["reference"]},
             {"id":"test-video","title":"Test pattern video","kind":"video","gpu":"CPU","pricePerSecond":null,"installed":true,"inputs":[]}]}
            """.utf8))
        if let info { model.connections.status[gpu.id] = .gpuOnline(info) }
        await model.connections.test(studio.id)
        panel(.servers)
        await render(model, to: dir.appendingPathComponent("51-gpu-server.png"))
        await render(sheet(ServerEditor(connection: ServerConnection(name: "", kind: .gpu, baseURL: "https://")).environment(model)),
                     to: dir.appendingPathComponent("52-gpu-server-editor.png"), size: CGSize(width: 500, height: 420))
        if let preset = model.preset(id: "cloud-wan-t2v") {
            let doc = model.openPreset(preset)
            doc.nodeStates = ["cloud": .done(seconds: 61.4, peakMemory: nil), "save": .done(seconds: 0.2, peakMemory: nil)]
            doc.nodeStatus = ["cloud": "GPU 23.5 s + 48 s loading · ≈ $0.078"]
            model.selection = ["cloud"]
            panel(nil)
            await render(model, to: dir.appendingPathComponent("53-cloud-node.png"))
            model.selection = []
            model.closeTab(doc.id)
        }
        // 54. The Cloud GPU speech node: voice picker and the clone / design / built-in rule.
        if let preset = model.preset(id: "cloud-speech") {
            let doc = model.openPreset(preset)
            doc.nodeStates = ["cloud": .done(seconds: 4.1, peakMemory: nil), "save": .done(seconds: 0.1, peakMemory: nil)]
            doc.nodeStatus = ["cloud": "GPU 3.2 s · ≈ $0.0017"]
            model.selection = ["cloud"]
            panel(nil)
            await render(model, to: dir.appendingPathComponent("54-cloud-speech.png"))
            model.selection = []
            model.closeTab(doc.id)
        }
        // 55. A LoRA from the library, picked in the Cloud GPU LoRA node (a throwaway library, no network).
        if model.store == nil { model.store = Self.store }
        if let preset = model.preset(id: "cloud-flux-lora"), let lib = model.store?.library {
            let savedModels = ModelPaths.directory
            ModelPaths.directory = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-library-\(UUID().uuidString)")
            let thumbDir = ModelPaths.directory.appendingPathComponent("library/thumbs")
            try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
            try? ImageArray.savePNG(MLXArray.ones([64, 64, 4]) * MLXArray([0.85, 0.55, 0.35, 1.0] as [Float]),
                                    to: thumbDir.appendingPathComponent("hands.png"))
            try? Library.save([LibraryEntry(
                id: "hands", kind: .lora, family: "flux.1", title: "Hands XL · Hand F1D v2.0",
                link: "https://civitai.com/models/200255?modelVersionId=804967", source: nil, fileName: "Hand v2.safetensors",
                sha256: nil, bytes: 343_805_376, baseModel: "Flux.1 D", triggerWords: ["Detailed hand", "Hand", "Perfect hand"],
                thumbnail: "library/thumbs/hands.png", localFile: nil),
                LibraryEntry(
                id: "motion-booster", kind: .lora, family: "minimax-h3", title: "H3 Motion Booster (V0.2)",
                link: "https://civitai.com/models/2840146?modelVersionId=3228867", source: nil,
                fileName: "H3_Motion_BoosterV2.safetensors", sha256: nil, bytes: 150_000_000, baseModel: "MiniMax H3",
                triggerWords: [], thumbnail: nil, localFile: nil)])
            lib.reload()
            let doc = model.openPreset(preset)
            model.setLiteral(.string("hands"), node: "lora1", input: "lora", undoManager: nil)
            model.selection = ["lora1"]
            panel(nil)
            try? await Task.sleep(nanoseconds: 300_000_000)
            await render(model, to: dir.appendingPathComponent("55-lora-library.png"))
            model.selection = []
            model.closeTab(doc.id)
            // 57. A MiniMax H3 LoRA picked for the H3 video node (its menu lists only MiniMax H3 LoRAs).
            if let h3 = model.preset(id: "cloud-h3-t2v") {
                let doc = model.openPreset(h3)
                model.addCloudLoRA(nil, strength: 0.8, undoManager: nil)
                model.setLiteral(.string("motion-booster"), node: "lora1", input: "lora", undoManager: nil)
                model.selection = ["lora1"]
                panel(nil)
                try? await Task.sleep(nanoseconds: 300_000_000)
                await render(model, to: dir.appendingPathComponent("57-h3-lora.png"))
                model.selection = []
                model.closeTab(doc.id)
            }
            // 56. The Models window with those LoRAs in its LoRAs section.
            if let st = model.store {
                await render(ModelManagerView().mgWindow("Models").environment(model).environment(st),
                             to: dir.appendingPathComponent("56-models-loras.png"), size: CGSize(width: 760, height: 1400))
            }
            try? FileManager.default.removeItem(at: ModelPaths.directory)
            ModelPaths.directory = savedModels
            lib.reload()
        }
        model.connections.checksOnAppear = true
        for c in [gpu, studio] { model.connections.remove(c.id) }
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
            let host = NSHostingView(rootView: ContentView().environment(model).environment(store).mgRoot()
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
