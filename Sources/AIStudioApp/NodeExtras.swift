import AppKit
import GraphRuntime
import MGDesign
import MLXDiffusionCore
import MovieCore
import NodesRemote
import NodesStandard
import PromptStudio
import SwiftUI
import UniformTypeIdentifiers

/// Extra controls in the inspector for nodes that have a friendlier way to set them: a model menu, size presets,
/// the prompt's style and assistant, the mask editor, a voice preview.
struct NodeExtras: View {
    @Environment(AppModel.self) private var model
    @Environment(ModelStore.self) private var store
    let node: GraphNode
    private var undoManager: UndoManager? { model.activeUndoManager }

    var body: some View {
        // Only at the top level: the helpers rewire the top-level graph.
        if model.editingPath.isEmpty {
            switch node.type {
            case "LoadModel": modelSection
            case "EmptyLatent": sizeSection(GraphTemplates.sizePresets, video: false)
            case "EmptyVideoLatent":
                sizeSection(VideoFamily.of(path: modelPathOfGraph) == .wan ? GraphTemplates.wanSizePresets
                            : GraphTemplates.videoSizePresets, video: true)
            case "TextEncode": promptSection
            case "LoadImage", "LoadMask": imageSection
            case "LoadVideo", "LoadAudio": mediaSection
            case "TextToSpeech": voiceSection
            case let t where RemoteNodes.types.contains(t):
                promptBuilderButton
                gpuServerSection
            case "PromptEngine":
                promptEngineSection
            case "RemoteLoRA":
                loraLinkPreview
                Text("A LoRA for a Cloud GPU image or video node (FLUX.1 dev, Qwen-Image, SD 3.5 Large, SDXL, Anima, Chroma, Wan 2.2, MiniMax H3, LTX-2.3), picked from the library (Models window). One "
                     + "added from a link is downloaded by the server itself; a file is uploaded with the first job. "
                     + "Chain up to four; strength 0 skips one.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            case "LoRA":
                loraLinkPreview
                Text("A LoRA for this workflow's model, picked from the library (Models window): add one from a "
                     + "Civitai or Hugging Face link, or a file. One that isn't on this Mac yet is downloaded on the "
                     + "first run. Trigger words from Civitai show on the node.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            default: EmptyView()
            }
        }
    }

    var b: LiteralBindings { LiteralBindings(model: model, undoManager: undoManager, editor: true) }

    /// The picked library LoRA's card.
    @ViewBuilder var loraLinkPreview: some View {
        if case .value(.string(let id))? = node.inputs["lora"], !id.isEmpty, let item = store.library.item(id) {
            LibraryItemCard(node: node, item: item)
        }
    }

    // MARK: Prompt Builder (Cloud GPU image and video nodes)

    /// Opens the Prompt Builder for this node, writing for its model (an SDXL fine-tune's base model picks Pony or
    /// Illustrious tags). Nodes whose prompt is wired from another node don't get it.
    @ViewBuilder var promptBuilderButton: some View {
        let base: String? = {
            guard case .value(.string(let id))? = node.inputs["model"], !id.isEmpty else { return nil }
            return store.library.item(id)?.baseModel
        }()
        if let pm = PromptBuilderDraft.promptModel(nodeType: node.type, baseModel: base) {
            let linked: Bool = { if case .link? = node.inputs["prompt"] { return true }; return false }()
            MGSection("Prompt") {
                HStack(spacing: 8) {
                    Button {
                        openPromptBuilder(pm)
                    } label: {
                        Label("Prompt Builder…", systemImage: "square.grid.3x3.square")
                    }
                    .mgHelp(linked ? "The prompt comes from another node"
                            : "Build the prompt from choices, written the way \(pm.title) reads best")
                    Button {
                        model.openPromptDock(promptTarget(pm), in: model.active)
                    } label: {
                        Label("Engine Chat…", systemImage: "wand.and.stars")
                    }
                    .mgHelp(linked ? "The prompt comes from another node"
                            : "A prompt chat beside the graph: describe the picture, and an agent writes the prompt for \(pm.title), drafts it, checks it and fixes it (a cost card before each draft); Use in Node puts a try here")
                    .mgTestAnchor("engine-chat-button")
                }
                .controlSize(.small)
                .disabled(linked)
            }
        }
    }

    /// The Prompt Builder sheet for this node.
    func openPromptBuilder(_ pm: PromptModel) { model.promptBuilderTarget = promptTarget(pm) }

    func promptTarget(_ pm: PromptModel) -> PromptBuilderTarget {
        let schema = model.schema(for: node)
        return PromptBuilderTarget(id: node.id, model: pm, takesNegative: schema?.input("negative") != nil,
                                   loraFamily: schema?.input("loras") != nil ? RemoteNodes.libraryFamilies[node.type] : nil)
    }

    // MARK: Prompt Engine node

    @ViewBuilder var promptEngineSection: some View {
        let names = model.promptsModel.savedCharacters().map(\.name).sorted()
        // The node's own `character` field is hidden in Inputs (unless it's wired): this menu sets it.
        let linked: Bool = { if case .link? = node.inputs["character"] { return true }; return false }()
        let current = b.string(node.id, "character").wrappedValue
        MGSection("Prompt Engine") {
            if !linked {
                MGFormRow("Character") {
                    Picker("", selection: b.string(node.id, "character")) {
                        Text("None").tag("")
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                        if !current.isEmpty, !names.contains(current) { Text("\(current) (not saved)").tag(current) }
                    }
                    .labelsHidden()
                    .disabled(names.isEmpty && current.isEmpty)
                    .mgHelp(names.isEmpty ? "Save a character in Characters to draw them with their face and LoRAs"
                            : "Drafts draw this character with their face reference, LoRAs and fine-tune")
                }
            }
            Text("An agent turns the idea into a prompt for the target model: it drafts it on the GPU server, looks, fixes "
                 + "what's wrong and passes the best prompt, negative, LoRAs, seed and picture on. Each draft waits on a cost "
                 + "sheet; the engine's language model is billed per GPU second too. The same idea and settings reuse the "
                 + "last result.")
                .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            if let s = model.promptEngineNodeSession {
                Text(s.record.status.isEmpty ? "Starting…" : s.record.status).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
        }
    }

    // MARK: GPU server (Cloud GPU nodes)

    @ViewBuilder var gpuServerSection: some View {
        let store = model.connections
        let servers = store.gpuServers
        let selection = b.string(node.id, "server")
        MGSection("GPU Server") {
            if servers.isEmpty {
                Text("These nodes run on a GPU server: Modal (billed per second) or your own GPU box.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
                Button("Add a GPU Server…") { model.showServersPanel = true }
            } else {
                MGFormRow("Server") {
                    MGPicker(selection: selection,
                             options: [("", "First (\(servers[0].name))")] + servers.map { ($0.id, $0.name) }
                                + (selection.wrappedValue.isEmpty || servers.contains { $0.id == selection.wrappedValue }
                                   ? [] : [(selection.wrappedValue, "Removed server")]),
                             maxWidth: 220)
                }
                let id = selection.wrappedValue.isEmpty ? servers[0].id : selection.wrappedValue
                if case .gpuOnline(let info)? = store.status[id], let taskID = RemoteNodes.taskID(forNodeType: node.type),
                   let task = info.task(taskID) {
                    Text(task.installed
                         ? "\(task.gpu)" + (task.pricePerSecond.map { String(format: ", $%.2f an hour with its memory and CPU, billed per second", $0 * 3600) } ?? "")
                         : "\(task.title) isn't downloaded on this server yet: run its download step.")
                        .font(.mgSubheadline).foregroundStyle(task.installed ? MG.secondaryLabel : MG.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    // A server with other built-in voices than this app knows: offer its own list.
                    if let voices = task.params?["voice"]?.choices, voices != RemoteNodes.speechVoices {
                        MGFormRow("Server voice") {
                            MGPicker(selection: b.string(node.id, "voice"), options: voices.map { ($0, $0) }, maxWidth: 220)
                        }
                    }
                }
            }
            if node.type == "RemoteWanTextToVideo" || node.type == "RemoteWanImageToVideo" {
                Text("The negative prompt works with fast on too: it steers inside the model (Normalized Attention "
                     + "Guidance, a few percent slower). With fast off, or guidance above 1, it uses classifier-free "
                     + "guidance, which runs each step twice.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteLongCatAvatar" {
                Text("A talking clip from a picture and speech, 8 steps. Connect audio 2 for a second speaker: audio "
                     + "is the left-hand person, audio 2 the right-hand one, on one timeline (pad each with silence "
                     + "where the other speaks). Use clean speech, with no music under it.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteInfiniteTalk" {
                Text("Dubs a clip: the speaker's lips, head and body follow the new speech, and the camera move stays. "
                     + "The result is as long as the speech; past the clip's end its last frame holds.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteWanAnimate" {
                Text("The picture's character moves as the person in the clip moves, expressions included, in the "
                     + "picture's scene (not the clip's). Use a full-body picture for a full-body clip. Start and seconds "
                     + "pick the part of the clip to copy; its sound stays on the result.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteTextToSpeech" {
                Text("Connect a reference clip to clone its voice (a few seconds; its transcript helps). Otherwise it "
                     + "speaks with the chosen voice, or with \"designed\", a new voice made from the description. "
                     + "With a built-in voice, the description sets the delivery (\"excited, whispering\").")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteH3Image" {
                Text("A picture from the prompt, or from up to four reference pictures named in the prompt as "
                     + "<Picture 1>…<Picture 4> (\"the woman in <Picture 1> sits in the café of <Picture 2>\"). It "
                     + "follows long, detailed descriptions best. Six fixed steps, no negative prompt. MiniMax H3 "
                     + "Image's licence excludes the US, EU, UK and Korea without MiniMax's own licence.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteHunyuan3D" {
                Text("Hunyuan3D 2.1 turns one picture of an object into a 3D model with PBR textures (GLB for game "
                     + "engines, USDZ for viewing). About a minute per textured model on an L40S. Connect a 3D model "
                     + "to mesh to redo only its texture. Licence: not for the EU, UK or South Korea.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteMeshOps" {
                Text("Rotates, resizes, moves the pivot and cuts the faces of a 3D model on the server's CPU (no GPU; a "
                     + "fraction of a cent). Size is in metres along the chosen axis; 0 keeps it, and so does 0 faces. "
                     + "Every run writes a new GLB and USDZ, so a GLB without a USDZ gets one.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteH3Video" || node.type == "RemoteH3References" {
                Text((node.type == "RemoteH3Video"
                      ? "A clip with its own sound (dialogue, effects, ambience), 5–15 s at 24 fps: from the prompt "
                        + "alone, or from a first and/or last frame. "
                      : "A clip from reference pictures and voice or music clips (2–15 s each); name them in the "
                        + "prompt as <Picture 1>, <Audio 1>. ")
                     + "Write dialogue as <d>[English] the line</d>. Fast: the Turbo LoRA, 8 steps, for iterating. "
                     + "Off (Quality): the full model, 49 steps, about six times the GPU time, for the final render. MiniMax H3's licence excludes the US, EU, UK and Korea without MiniMax's "
                     + "own licence, and products made with it must show \"MiniMax H3\".")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteLTX23" {
                Text("A clip with synchronized sound, 1\u{2013}10 s: from the prompt alone, or from a start picture "
                     + "(connect Load Image to image). Fast runs the official distilled model, 8 steps, for iterating; off (Quality): the full "
                     + "model, 30 steps with guidance and a negative prompt, several times the GPU time, for the final render. A fine-tune from the library keeps its own weights.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
            if node.type == "RemoteBreezeSpeech" {
                Text("English and Chinese. Connect a reference clip and type its exact transcript to clone its voice; "
                     + "add an instruction to direct it (\"slowly, restrained\"). Without a clip, the instruction "
                     + "describes a new voice. Vocal events go in the text: (laugh), (sigh), (clears throat). "
                     + "Breeze TTS 2 is for research and non-commercial use only, and so is what it makes.")
                    .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { for c in servers where store.status[c.id] == nil || store.status[c.id] == .unknown { await store.test(c.id) } }
    }

    var modelPathOfGraph: String {
        guard let m = model.firstNode(ofType: "LoadModel"), case .value(.string(let p))? = m.inputs["path"] else { return "" }
        return p
    }

    // MARK: model

    @ViewBuilder var modelSection: some View {
        let path = b.string(node.id, "path")
        let catalog = ModelCatalog.entries.compactMap { e in store.installedURL(e.id).map { ($0.standardizedFileURL.path, e.name) } }
        // Fine-tunes installed from links (Models window › Models from Links).
        let linked = store.library.macModels().map { ($0.url.standardizedFileURL.path, "\($0.title) (fine-tune)") }
        let installed = catalog + linked
        MGSection("Model") {
            MGFormRow("Model") {
                let current = URL(fileURLWithPath: path.wrappedValue).standardizedFileURL.path
                MGPicker(selection: Binding(get: { current }, set: { p in setModel(p) }),
                         options: installed
                            + (installed.contains { $0.0 == current }
                               ? [] : [(current, (path.wrappedValue as NSString).lastPathComponent)]),
                         maxWidth: 220)
            }
            HStack {
                Button("Choose Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.message = "Choose a model folder (with model_index.json or the model's config)."
                    if panel.runModal() == .OK, let url = panel.url { setModel(url.path) }
                }
                Spacer()
                Text(model.modelStatus).font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    /// Points this loader at another model, rewiring image-to-image for models that need it (Flux).
    func setModel(_ path: String) {
        model.mutate("Change Model", undoManager: undoManager) { g in
            try? g.setValue(.string(path), node: node.id, input: "path")
            g = AppModel.syncingImg2Img(g)
        }
    }

    // MARK: size

    @ViewBuilder func sizeSection(_ presets: [(name: String, width: Int, height: Int)], video: Bool) -> some View {
        let w = b.int(node.id, "width"), h = b.int(node.id, "height")
        MGSection("Size") {
            MGFormRow("Preset") {
            MGPicker(selection: Binding(
                get: {
                    if w.wrappedValue == 0 && h.wrappedValue == 0 { return -2 }
                    return presets.firstIndex { $0.width == w.wrappedValue && $0.height == h.wrappedValue } ?? -1
                },
                set: { i in
                    guard i >= 0 || i == -2 else { return }
                    let (pw, ph) = i == -2 ? (0, 0) : (presets[i].width, presets[i].height)
                    model.mutate("Change Size", undoManager: undoManager) { g in
                        try? g.setValue(.int(pw), node: node.id, input: "width")
                        try? g.setValue(.int(ph), node: node.id, input: "height")
                    }
                }),
                options: (video ? [] : [(-2, "Match reference image")]) + presets.indices.map { ($0, presets[$0].name) }
                    + [(-1, "Custom")])
            }
        }
    }

    // MARK: prompt

    @ViewBuilder var promptSection: some View {
        MGSection("Prompt Tools") {
            if model.assistantMode != nil {
                HStack(spacing: 8) {
                    MGSpinner().controlSize(.small)
                    Text(model.assistantMode == .describe ? "Describing the image…" : "Rewriting the prompt…")
                        .font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                    Spacer()
                    Button("Stop") { model.stopAssistant() }
                }
            } else {
                HStack {
                    Button { model.runAssistant(.enhance, node: node.id, undoManager: undoManager) } label: {
                        Label("Enhance", systemImage: "wand.and.stars")
                    }
                    .disabled(!model.canEnhance(node.id))
                    .mgHelp("Rewrite the idea as a detailed prompt (or the edit instruction as a clear one) with Qwen")
                    Button { model.runAssistant(.describe, node: node.id, undoManager: undoManager) } label: {
                        Label("Describe Image", systemImage: "text.viewfinder")
                    }
                    .disabled(!model.canDescribe(node.id))
                    .mgHelp("Write a prompt that describes the image wired to this node")
                }
                .controlSize(.small)
            }
            MGFormRow("Style") {
                MGPicker(selection: Binding(
                    get: { model.graph.metadata?[AppModel.styleKey(node.id)] },
                    set: { model.setStyle($0, node: node.id, undoManager: undoManager) }),
                         options: [(String?.none, "None")] + model.styles.map { (String?.some($0.name), $0.name) })
            }
            if let style = model.style(of: node.id) {
                Text(style.template).font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).lineLimit(2)
            }
            // verbatim: as a Markdown string, __name__ would render as bold "name".
            Text(verbatim: "{a|b|c} picks one option per run; __name__ picks a line from wildcards/name.txt.")
                .font(.mgFootnote).foregroundStyle(.tertiary)
        }
    }

    // MARK: image

    @ViewBuilder var imageSection: some View {
        let path = model.resolvedPath(b.string(node.id, "path").wrappedValue)
        let isReference = model.referenceImageNode?.id == node.id
        MGSection(node.type == "LoadMask" ? "Mask" : "Image") {
            if !path.isEmpty {
                HStack(spacing: 10) {
                    Thumbnail(path: path, maskPath: isReference ? model.maskPath : nil).frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 3) {
                        Text((path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if let size = Thumbnail.pixelSize(path) {
                            Text(verbatim: "\(size.width) × \(size.height)").font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
                        }
                        if isReference {
                            Text(model.maskPath != nil ? "Inpainting: only the painted area changes."
                                 : model.isOutpainting ? "Outpainting: the new border is generated."
                                 : model.isImg2Img ? "Image to image: redrawn from the prompt."
                                 : "Editing: describe the change in the prompt.")
                                .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
                        }
                    }
                }
            }
            HStack {
                Button("Choose…") {
                    let binding = b.string(node.id, "path")
                    model.chooseAsset([.image], title: node.type == "LoadMask" ? "Mask" : "Image",
                                      message: "Images from elsewhere are copied into Assets › Input.",
                                      asMask: node.type == "LoadMask") { url in
                        binding.wrappedValue = model.storedPath(url)
                    }
                }
                if isReference, !path.isEmpty, model.hasImageSampler {
                    Button(model.maskPath == nil ? "Paint Mask…" : "Edit Mask…") {
                        model.maskEditorTarget = MaskEditorTarget(imageNode: node.id, imagePath: path)
                    }
                    if model.maskPath != nil { Button("Clear Mask") { model.remove(.inpaint) } }
                }
            }
            .controlSize(.small)
        }
    }

    // MARK: video & audio

    @ViewBuilder var mediaSection: some View {
        let stored = b.string(node.id, "path").wrappedValue
        let isVideo = node.type == "LoadVideo"
        MGSection(isVideo ? "Video" : "Sound") {
            if !stored.isEmpty {
                Text((stored as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
            Button("Choose…") {
                let binding = b.string(node.id, "path")
                model.chooseAsset(isVideo ? [.movie] : [.audio], title: isVideo ? "Video" : "Sound",
                                  message: "Files from elsewhere are copied into Assets › Input.") { url in
                    binding.wrappedValue = model.storedPath(url)
                }
            }
            .controlSize(.small)
        }
    }

    // MARK: voice

    @ViewBuilder var voiceSection: some View {
        MGSection("Voice") {
            Button {
                model.previewVoice(b.string(node.id, "voice").wrappedValue, speed: b.double(node.id, "speed").wrappedValue,
                                   modelPath: modelPathOfGraph)
            } label: { Label("Preview Voice", systemImage: "play.circle") }
                .disabled(model.isRunning)
            Text("Grades (A to F) are from the model's authors: how well each voice was trained.")
                .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
        }
    }
}
