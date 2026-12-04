import CharacterCore
import Foundation
import MovieCore
import MovieStudio
import NodesRemote
import Characters

/// One Prompt Builder preview: the picture and everything that made it.
package struct PromptPreviewShot: Codable, Identifiable, Equatable {
    package var id = UUID()
    /// The PNG's name in the previews folder.
    package var file: String
    package var prompt: String
    package var negative: String
    package var model: PromptModel
    package var seed: Int
    var date = Date()
    package var costUSD: Double?
    /// The choices, to restore them ("Use These Choices") and to say what changed between two previews.
    package var draft: PromptBuilderDraft

    package init(id: UUID = UUID(), file: String, prompt: String, negative: String, model: PromptModel, seed: Int,
                 date: Date = Date(), costUSD: Double?, draft: PromptBuilderDraft) {
        self.id = id; self.file = file; self.prompt = prompt; self.negative = negative; self.model = model
        self.seed = seed; self.date = date; self.costUSD = costUSD; self.draft = draft
    }
}

/// The Prompt Builder's preview: draws the written prompt on the first GPU server, on the model it was written for.
/// With a linked character on their own image family it draws through `CharacterArt` (their face, LoRAs and
/// fine-tune); otherwise through `PromptPreview`'s one-node graph.
extension PromptsModel {
    package static let maxPromptPreviews = 60

    package var promptPreviewFolder: URL { library.root.appendingPathComponent("prompt-previews") }
    private var promptPreviewIndex: URL { promptPreviewFolder.appendingPathComponent("index.json") }

    /// The saved previews, newest first.
    package func promptPreviews() -> [PromptPreviewShot] {
        guard let data = try? Data(contentsOf: promptPreviewIndex),
              let shots = try? JSONDecoder().decode([Lossy<PromptPreviewShot>].self, from: data) else { return [] }
        return shots.compactMap(\.value)  // a preview of a model the app no longer has (SD 1.5) is skipped
    }

    package func promptPreviewURL(_ shot: PromptPreviewShot) -> URL { promptPreviewFolder.appendingPathComponent(shot.file) }

    package func savePromptPreviews(_ shots: [PromptPreviewShot]) throws {
        try FileManager.default.createDirectory(at: promptPreviewFolder, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(shots).write(to: promptPreviewIndex, options: .atomic)
    }

    package func deletePromptPreview(_ shot: PromptPreviewShot) {
        try? FileManager.default.removeItem(at: promptPreviewURL(shot))
        try? savePromptPreviews(promptPreviews().filter { $0.id != shot.id })
    }

    /// The linked character, when the preview draws through their own art model (the draft's model is one their
    /// family writes for).
    package func previewCharacter(_ draft: PromptBuilderDraft) -> Companion? {
        guard let id = draft.characterID, let c = charactersModel.character(id) else { return nil }
        return Self.characterModels(c.artModel.family).contains(draft.model) ? c : nil
    }

    /// The models a character of an art family is drawn on with their face, LoRAs and fine-tune.
    package static func characterModels(_ family: CharacterCore.ArtModel.Family) -> Set<PromptModel> {
        switch family {
        case .sdxl: [.sdxl, .sdxlPony, .sdxlIllustrious]
        case .chroma: [.chroma]
        case .minimax: [.minimaxImage]
        }
    }

    /// The saved characters (the list loaded at start, or the store's when it isn't loaded yet).
    package func savedCharacters() -> [Companion] {
        characters.isEmpty ? charactersModel.characterStore.list() : characters
    }

    /// The server task a preview runs (for its price); nil for video models.
    package func previewTask(_ draft: PromptBuilderDraft) -> String? {
        if let c = previewCharacter(draft) { return CharacterArt.task(c.artModel.family) }
        return PromptPreview.task(draft.model)
    }

    /// Checks the first GPU server unless it's already known to be online (the app's check, which also waits for one
    /// another screen already started).
    package func checkGPUServer() async { await host.checkGPUServer() }

    /// What one preview would cost on the first GPU server, and whether its model is loaded; nil when the server is
    /// offline or the price isn't known.
    /// `written`: a prompt written elsewhere (the prompt engine's) instead of the draft's.
    package func promptPreviewEstimate(_ draft: PromptBuilderDraft, written: WrittenPrompt? = nil) -> (usd: Double, warm: Bool, seconds: Double)? {
        guard let server = gpuServerIDs.first, let task = previewTask(draft),
              let info = gpuInfo(server), let price = info.task(task)?.pricePerSecond
        else { return nil }
        let timings = GPUTimings.load(gpuTimingsURL)
        let (w, h) = PromptPreview.size(draft.model, aspect: draft.aspect)
        let warm = timings.isWarm(task: task, idleSeconds: Double(info.idleSeconds ?? 120))
        // Qwen-Image's fast and full modes are timed apart.
        let fast = previewCharacter(draft) == nil
            && PromptPreview.runsFast(draft.model, negative: !((written ?? draft.written)?.negative ?? "").isEmpty,
                                      fast: draft.fast) == true
        let timing = GPUTimings.timingTask(task, fast: fast)
        var seconds = timings.seconds(task: timing, megapixels: Double(w * h) / 1e6)
        if !warm { seconds += timings.loadSeconds(task: timing) }
        return (seconds * price, warm, seconds)
    }

    /// Draws one preview of the draft (with its own seed) and keeps it with the newest `maxPromptPreviews`.
    package func previewPrompt(_ draft: PromptBuilderDraft, progress: @escaping @MainActor (String) -> Void = { _ in })
        async throws -> PromptPreviewShot
    {
        if let problem = draft.problem { throw PromptPreviewError.refused(problem) }
        guard PromptPreview.nodeType(draft.model) != nil else { throw PromptPreviewError.video }
        guard let server = gpuServerIDs.first else { throw PortraitError.noServer }
        let (template, render, written) = try await previewJob(draft, server: server)
        let (outputs, jobs) = try await runHeadlessGraph(template: template, render: render, title: "Prompt preview",
                                                         progress: progress)
        return try keepPreview(draft, written: written, outputs: outputs, jobs: jobs)
    }

    /// The graph and values one preview of `draft` runs (also the dry run's, which prints its LoRA nodes).
    /// `override`: a prompt written elsewhere (the prompt engine's) instead of the draft's own.
    package func previewJob(_ draft: PromptBuilderDraft, server: String, written override: WrittenPrompt? = nil) async throws
        -> (template: MovieTemplate, render: MovieArt.Render, written: WrittenPrompt)
    {
        if let problem = draft.problem { throw PromptPreviewError.refused(problem) }
        guard PromptPreview.nodeType(draft.model) != nil else { throw PromptPreviewError.video }
        let (w, h) = PromptPreview.size(draft.model, aspect: draft.aspect)
        // The builder's LoRAs that are still in the library (a removed one would fail the job).
        let picked = PromptPreview.takesLoRAs(draft.model)
            ? draft.loras.filter { !$0.id.isEmpty && loraLibrary?.item($0.id) != nil }.map { (id: $0.id, strength: $0.strength) }
            : []
        let template: MovieTemplate
        var render: MovieArt.Render
        let written: WrittenPrompt
        if let c = previewCharacter(draft) {
            // CharacterArt.render adds MiniMax's face lead itself, so the prompt is written without one.
            var d = draft
            d.faceReference = false
            guard let wp = override ?? d.written else { throw PromptPreviewError.empty }
            written = wp
            try CharacterArt.check(wp.prompt)
            let context = charactersModel.artContext(c)
            var who = c
            who.artModel.variant = draft.variant.isEmpty ? nil : draft.variant
            render = CharacterArt.render(who, prompt: wp.prompt, seed: draft.seed, server: server,
                                         face: await charactersModel.faceReference(c), negative: wp.negative, context: context)
            render.values["width"] = .int(w)
            render.values["height"] = .int(h)
            // The character's own LoRAs first, then the builder's, up to the limit.
            let own = min(c.loras.count, CharacterArt.maxLoRAs)
            let extra = Array(picked.prefix(CharacterArt.maxLoRAs - own))
            render.values.merge(PromptPreview.loraValues(extra, first: own + 1)) { $1 }
            template = CharacterArt.template(c.artModel.family, loras: own + extra.count)
        } else {
            guard let wp = override ?? draft.written else { throw PromptPreviewError.empty }
            written = wp
            try CharacterArt.check(wp.prompt)
            guard let t = PromptPreview.template(draft.model, negative: !wp.negative.isEmpty, fast: draft.fast,
                                                 loras: picked.count) else {
                throw PromptPreviewError.video
            }
            template = t
            var values = PromptPreview.values(wp, model: draft.model, seed: draft.seed, aspect: draft.aspect,
                                              server: server, fineTune: draft.variant)
            values.merge(PromptPreview.loraValues(picked)) { $1 }
            render = MovieArt.Render(values: values, unusedPictures: [])
        }
        guard !written.prompt.isEmpty else { throw PromptPreviewError.empty }
        return (template, render, written)
    }

    package func keepPreview(_ draft: PromptBuilderDraft, written: WrittenPrompt, outputs: CharacterGraphRun,
                             jobs: [RemoteJobRecord]) throws -> PromptPreviewShot {
        let cost = recordGPUJobs(jobs)
        guard let image = outputs.images.first else { throw MovieArtError.noImage }
        try FileManager.default.createDirectory(at: promptPreviewFolder, withIntermediateDirectories: true)
        let shot = PromptPreviewShot(file: "preview-\(UUID().uuidString.prefix(8).lowercased()).png",
                                     prompt: written.prompt, negative: draft.model.takesNegative ? written.negative : "",
                                     model: draft.model, seed: draft.seed, costUSD: cost, draft: draft)
        try MovieComposer.writePNG(image, to: promptPreviewURL(shot))
        var shots = [shot] + promptPreviews()
        for old in shots.dropFirst(Self.maxPromptPreviews) { try? FileManager.default.removeItem(at: promptPreviewURL(old)) }
        shots = Array(shots.prefix(Self.maxPromptPreviews))
        try savePromptPreviews(shots)
        return shot
    }
}

package enum PromptPreviewError: Error, CustomStringConvertible {
    case refused(String), video, empty
    package var description: String {
        switch self {
        case .refused(let why): why
        case .video: "The preview draws stills: pick an image model."
        case .empty: "Describe something first."
        }
    }
}

/// One element of a list that decodes to nil instead of failing the whole list.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
