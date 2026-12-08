import Agent
import CharacterCore
import Characters
import Foundation
import LLMClient
import MovieCore
import NodesRemote
import NodesStandard

/// What the prompt tools record and show while an agent works: the checklist, the drafts, the verdicts and the end.
/// The headless engine shows it in the Prompt Builder; the Studio agent keeps one per reply.
@MainActor @Observable
package final class PromptEngineRecord {
    package var checklist: [String] = []
    package var tries: [EngineTry] = []
    package var verdicts: [EngineVerdict] = []
    package var result: EngineResult?
    /// What's happening now ("Drafting try 2…").
    package var status = ""
    package var gpuUSD = 0.0
    package var llmUSD = 0.0
    /// The model of the last `write_prompt` and the last `draft` (Studio's `set_prompt` checks them against its node).
    package var lastWritten: PromptModel?
    package var lastDrafted: PromptModel?

    package init() {}

    package func verdict(_ n: Int) -> EngineVerdict? { verdicts.last { $0.attempt == n } }

    package func finish(best n: Int?, notes: String) {
        let best = n.flatMap { k in tries.first { $0.n == k } } ?? tries.last
        result = EngineResult(best: best, notes: notes, checklist: checklist, tries: tries, verdicts: verdicts,
                              gpuUSD: gpuUSD, llmUSD: llmUSD)
    }
}

/// Where the prompt tools run: the app, the record, the model the result must use, the character drafts draw, and
/// the cost sheet (each host shows it its own way and says whether the user pressed Run).
@MainActor
package protocol PromptToolHost: AnyObject {
    var app: PromptsModel? { get }
    var record: PromptEngineRecord { get }
    /// The model every draft must use (a node's target), nil: the agent picks.
    var fixedModel: PromptModel? { get }
    /// The saved character drafts draw (their face and LoRAs).
    var characterID: UUID? { get }
    /// Shows the cost sheet and waits: true when the user pressed Run.
    func approve(_ estimate: CostEstimate) async throws -> Bool
    /// Every draft's shape when the host fixes it (a node's aspect), nil: the agent picks.
    var aspect: PromptPreview.Aspect? { get }
    /// The run ends with `finish` (the headless engine); false: the agent ends its reply instead (chats, Studio).
    var usesFinish: Bool { get }
    /// LoRAs every draft uses on the models they fit (a prompt chat's header), before the agent's own.
    var pinnedLoRAs: [PromptLoRAPin] { get }
    /// A library fine-tune every draft on the model it runs on uses, over the agent's own (a prompt chat's header).
    var pinnedFineTune: String? { get }
    /// The speed every video draft runs at (a prompt chat's header), over the agent's own `fast`/`fastest`; nil: the agent picks.
    var pinnedVideoSpeed: ClipSpeed? { get }
}

extension PromptToolHost {
    package var aspect: PromptPreview.Aspect? { nil }
    package var usesFinish: Bool { true }
    package var pinnedLoRAs: [PromptLoRAPin] { [] }
    package var pinnedFineTune: String? { nil }
    package var pinnedVideoSpeed: ClipSpeed? { nil }
}

/// The prompt tools: the rule book, writing and checking a prompt, drafting it on the GPU behind a cost sheet, and
/// recording the checklist, verdicts and the end. Shared by the headless prompt engine and the Studio agent.
package enum PromptTools {
    static let names: Set<String> = ["set_checklist", "draft_models", "model_rules", "write_prompt", "draft", "verdict",
                                     "finish"]

    /// The GPU server's seeds are 32-bit (0…4294967295); it refuses anything larger.
    package static let maxSeed = Int(UInt32.max)

    /// The draft's seed: the one asked for, folded into the server's range (models pick 10-digit seeds past it), or a
    /// random one.
    static func seed(_ asked: Int?) -> Int {
        guard let asked else { return Int.random(in: 0...maxSeed) }
        return asked & maxSeed
    }

    /// `finish`: only the engine ends with it (the Studio agent ends its reply instead).
    package static func tools(_ host: PromptToolHost, finish: Bool = true) -> [any AgentTool] {
        let models: LLMClient.JSONValue = .object(["type": .string("string"),
                                                   "enum": .array(PromptModel.allCases.map { .string($0.rawValue) })])
        let loras: LLMClient.JSONValue = .object([
            "type": .string("array"),
            "description": .string("Library LoRAs, up to \(PromptPreview.maxLoRAs): their trigger words go first in the prompt."),
            "items": .object(["type": .string("object"), "properties": .object([
                "id": .object(["type": .string("string")]),
                "strength": .object(["type": .string("number"), "description": .string("0–1.5, default 0.8")]),
            ]), "required": .array([.string("id")])]),
        ])
        func obj(_ props: [String: LLMClient.JSONValue], _ required: [String]) -> LLMClient.JSONValue {
            .object(["type": .string("object"), "properties": .object(props), "required": .array(required.map { .string($0) })])
        }
        func str(_ d: String) -> LLMClient.JSONValue { .object(["type": .string("string"), "description": .string(d)]) }

        var out: [any AgentTool] = [
            HelperTool(name: "set_checklist", effect: .read,
                       description: "Sets what a passing result must show: visible things, one per item (\"whole body in frame, head to toe, shoes visible\", \"one person\", \"standing\", \"sunlit kitchen\"). Call it first; call it again to change the list.",
                       parameters: obj(["items": .object(["type": .string("array"), "items": .object(["type": .string("string")])])], ["items"]),
                       preview: { _ in ToolPreview(kind: .read, title: "Setting the checklist") },
                       run: { args in
                           let items = (args.raw["items"] as? [Any])?.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
                               .filter { !$0.isEmpty } ?? []
                           guard !items.isEmpty else { throw ToolError("give at least one item") }
                           await MainActor.run { host.record.checklist = items }
                           return ToolOutput("Checklist set: \(items.count) items.")
                       }),
            HelperTool(name: "draft_models", effect: .read,
                       description: "The installed picture (or video) models on the GPU server: price per draft, how long one takes, how each reads a prompt, and the library fine-tunes and LoRAs (with trigger words) that fit each.",
                       parameters: obj(["kind": .object(["type": .string("string"), "enum": .array([.string("image"), .string("video")])])], []),
                       preview: { _ in ToolPreview(kind: .read, title: "Listing the models") },
                       run: { args in
                           let video = args.string("kind") == "video"
                           // The server's status is only checked by some screens; right after launch it's unknown.
                           if let app = await MainActor.run(body: { host.app }) { await app.checkGPUServer() }
                           return ToolOutput(try await MainActor.run { try modelList(host, video: video) })
                       }),
            HelperTool(name: "model_rules", effect: .read,
                       description: "How a model reads a prompt: its section of the app's prompting rules (encoder and limit, tags or sentences, negatives, weights, what worked and what didn't). Read it before writing for that model.",
                       parameters: obj(["model": models], ["model"]),
                       preview: { a in ToolPreview(kind: .read, title: "Reading the rules for \(a.string("model") ?? "a model")") },
                       run: { args in
                           let m = try model(args)
                           return ToolOutput(PromptEngine.rules(for: m))
                       }),
            HelperTool(name: "write_prompt", effect: .read,
                       description: """
                       Writes the prompt for a model. Give `spec`, the description as fields, and the app's writer lays it out the way the model reads it (tags, sentences, a paragraph); or give `prompt` (and `negative`) written yourself when the rules call for wording the spec can't hold. Returns the prompt, the negative, its length and warnings. Spec fields: medium, subject (with count and adult age: "a 30-year-old adult woman"), pronoun (she/he/they/it), shot (framing), action, details/body/outfit (arrays of {tag, text, weight}), place, time, camera, lighting, mood, palette, composition (arrays of strings), text, avoid (the negative), without (exclusions as words, for models with no negative), triggerWords.
                       """,
                       parameters: obj(["model": models, "spec": .object(["type": .string("object")]),
                                        "prompt": str("A prompt written yourself instead of a spec."),
                                        "negative": str("With `prompt`: the negative."), "loras": loras,
                                        "fast": .object(["type": .string("boolean"), "description": .string("Fast mode. Video drafts (Wan 2.2, LTX-2.3, MiniMax H3): true = Fast (Wan Lightning 4 steps, LTX distilled 8, H3 Turbo 8) for iterating, false = Quality (Wan 40 steps, about 10× the cost; LTX 30; H3 49, about 6×) for a final render. Default true. Image models with a fast mode (Chroma Flash, SD 3.5 Turbo, Qwen Lightning): the fast mode, which ignores the negative.")])],
                                       ["model"]),
                       preview: { a in ToolPreview(kind: .read, title: "Writing the prompt for \(a.string("model") ?? "a model")") },
                       run: { args in
                           let m = try model(args)
                           try await MainActor.run { try checkFixed(host, m) }
                           await MainActor.run { host.record.lastWritten = m }
                           let words = await MainActor.run { triggerWords(host, draftLoRAs(host, args, model: m).loras) }
                           let written = try write(args, model: m, triggerWords: words)
                           let warnings = PromptEngine.warnings(prompt: written.prompt, negative: written.negative, model: m,
                                                                fast: args.bool("fast"), triggerWords: words)
                           let length = m.dialect == .tags ? "about \(PromptEngine.clipTokens(written.prompt)) CLIP tokens"
                               : "\(written.prompt.split(whereSeparator: \.isWhitespace).count) words"
                           var text = "Prompt (\(length)):\n\(written.prompt)"
                           text += m.takesNegative ? "\n\nNegative:\n\(written.negative)" : "\n\n(\(m.title) reads no negative.)"
                           text += warnings.isEmpty ? "\n\nNo warnings." : "\n\nWarnings:\n" + warnings.map { "- \($0)" }.joined(separator: "\n")
                           return ToolOutput(text)
                       }),
            HelperTool(name: "draft", effect: .studio,
                       description: "Draws one picture of a written prompt on the GPU server, so you can look at it; on a video model (wan, ltx-2.3, minimax-video) makes a short clip and shows it to you (the clip itself when you can watch video, else 4 of its frames). The user sees a cost sheet first and may decline. Pass the prompt and negative as write_prompt returned them. For a clip, draft its first frame on a picture model first, check it, then pass that try's number as `start`.",
                       parameters: obj(["model": models, "prompt": str("The prompt."), "negative": str("The negative (\"\" for none)."),
                                        "loras": loras,
                                        "aspect": .object(["type": .string("string"), "enum": .array(PromptPreview.Aspect.allCases.map { .string($0.rawValue) })]),
                                        "seed": .object(["type": .string("integer"), "minimum": .number(0), "maximum": .number(Double(maxSeed)),
                                                         "description": .string("0 to \(maxSeed). Keep it to see what a prompt change does; change it to see variety.")]),
                                        "fast": .object(["type": .string("boolean"), "description": .string("Chroma, SD 3.5, Qwen-Image: the fast mode (ignores the negative).")]),
                                        "fastest": .object(["type": .string("boolean"), "description": .string("MiniMax H3 video drafts only: Fastest (AnyFlow 2.0, 4 steps, about 0.6× Fast's GPU time). Implies fast.")]),
                                        "variant": str("A library fine-tune id from draft_models (\"\" = the base model)."),
                                        "character": str("A saved character's name (draft_models lists them): the draft draws them with their face reference, LoRAs and fine-tune, on a model of their art family."),
                                        "start": .object(["type": .string("integer"), "description": .string("Video models: the picture try to animate (its first frame). Wan without one makes the clip from text alone.")]),
                                        "seconds": .object(["type": .string("number"), "description": .string("Video models: the clip's length, \(Int(PromptPreview.videoDraftSeconds)) s by default, at most \(Int(PromptPreview.videoDraftMaxSeconds)) (MiniMax H3: always 5).")])],
                                       ["model", "prompt"]),
                       preview: { a in ToolPreview(kind: .run, title: "Drafting on \(a.string("model") ?? "a model")") },
                       runIn: { args, ctx in
                           // A model that sees and whose server takes uploads watches the clip itself.
                           try await draft(host, args, uploadVideo: ctx.vision ? ctx.uploadVideo : nil)
                       }),
            HelperTool(name: "verdict", effect: .read,
                       description: "Records your judgement of a draft against the checklist: pass or not, the items that fail, and the one change you'll make next.",
                       parameters: obj(["attempt": .object(["type": .string("integer")]), "pass": .object(["type": .string("boolean")]),
                                        "issues": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                                        "change": str("What you'll change next (\"\" when it passed).")],
                                       ["attempt", "pass"]),
                       preview: { a in ToolPreview(kind: .read, title: "Judging try \(a.int("attempt") ?? 0)") },
                       run: { args in
                           guard let n = args.int("attempt") else { throw ToolError("missing \"attempt\"") }
                           let issues = (args.raw["issues"] as? [Any])?.compactMap { $0 as? String } ?? []
                           let v = EngineVerdict(attempt: n, pass: args.bool("pass"), issues: issues, change: args.string("change") ?? "")
                           try await MainActor.run {
                               guard host.record.tries.contains(where: { $0.n == n }) else { throw ToolError("there's no try \(n)") }
                               host.record.verdicts.append(v)
                               host.record.status = v.pass ? "Try \(n) passed" : "Try \(n) needs work"
                           }
                           return ToolOutput(v.pass ? "Try \(n) passes." : "Try \(n) noted: \(issues.count) issues.")
                       }),
        ]
        if finish {
            out.append(HelperTool(name: "finish", effect: .read,
                                  description: "Ends the run with the best try (the one that passes, or the closest). Notes: what worked, in a sentence or two.",
                                  parameters: obj(["best": .object(["type": .string("integer")]), "notes": str("What worked.")], ["best"]),
                                  preview: { _ in ToolPreview(kind: .read, title: "Finishing") },
                                  run: { args in
                                      let n = args.int("best")
                                      await MainActor.run { host.record.finish(best: n, notes: args.string("notes") ?? "") }
                                      return ToolOutput("Finished. Reply with one line saying which try you chose and why; no more tools.")
                                  }))
        }
        return out
    }

    // MARK: the pieces

    static func model(_ args: ToolArgs) throws -> PromptModel {
        guard let s = args.string("model"), let m = PromptModel(rawValue: s) else {
            throw ToolError("\"model\" must be one of: \(PromptModel.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return m
    }

    @MainActor
    static func checkFixed(_ host: PromptToolHost, _ m: PromptModel) throws {
        // A clip's first frame may be drafted on any picture model.
        if let f = host.fixedModel, f != m, !(f.isVideo && !m.isVideo) {
            throw ToolError("the model is fixed to \(f.rawValue) for this run")
        }
    }

    static func loraArgs(_ args: ToolArgs) -> [(id: String, strength: Double)] {
        ((args.raw["loras"] as? [Any]) ?? []).compactMap { any in
            guard let d = any as? [String: Any], let id = d["id"] as? String, !id.isEmpty else { return nil }
            let s = (d["strength"] as? Double) ?? (d["strength"] as? Int).map(Double.init) ?? 0.8
            return (id, min(max(s, 0), 1.5))
        }
    }

    /// The LoRAs a draft on `m` uses: the host's pinned ones that fit its family first, then the agent's own (a LoRA in
    /// both keeps the agent's strength), at most `PromptPreview.maxLoRAs`; and the pinned ones left out, with why.
    @MainActor
    package static func draftLoRAs(_ host: PromptToolHost, _ args: ToolArgs, model m: PromptModel)
        -> (loras: [(id: String, strength: Double)], pinned: [String], skipped: [String]) {
        let lib = host.app?.loraLibrary
        let own = loraArgs(args)
        var out: [(id: String, strength: Double)] = []
        var pinned: [String] = []
        var skipped: [String] = []
        let family = PromptBuilderDraft.loraFamily(m)
        for p in host.pinnedLoRAs {
            guard let item = lib?.item(p.id) else { skipped.append("\(p.id) (not in the library any more)"); continue }
            guard let family, item.family.map({ LibraryEntry.fits($0, family) }) ?? true else {
                skipped.append("\(item.title) (not a \(m.title) LoRA)")
                continue
            }
            out.append((p.id, own.first { $0.id == p.id }?.strength ?? p.strength))
            pinned.append(item.title)
        }
        for l in own where !out.contains(where: { $0.id == l.id }) { out.append(l) }
        if out.count > PromptPreview.maxLoRAs {
            skipped += out[PromptPreview.maxLoRAs...].map { "\(lib?.item($0.id)?.title ?? $0.id) (past \(PromptPreview.maxLoRAs) LoRAs)" }
            out = Array(out.prefix(PromptPreview.maxLoRAs))
        }
        return (out, pinned, skipped)
    }

    /// The prompt with the pinned LoRAs' trigger words it lacks put first (the agent usually writes them in itself).
    @MainActor
    package static func withPinnedTriggers(_ prompt: String, _ host: PromptToolHost, pinned loras: [(id: String, strength: Double)]) -> String {
        let pinnedIDs = Set(host.pinnedLoRAs.map(\.id))
        let lower = prompt.lowercased()
        let missing = triggerWords(host, loras.filter { pinnedIDs.contains($0.id) }).filter { !lower.contains($0.lowercased()) }
        return missing.isEmpty ? prompt : missing.joined(separator: ", ") + ", " + prompt
    }

    /// Whether a library fine-tune runs on `m`: a whole model of its family, and for SDXL of its base (Pony and
    /// Illustrious fine-tunes are models of their own).
    package static func fineTuneFits(_ e: LibraryEntry, _ m: PromptModel) -> Bool {
        guard e.kind == .model, PromptPreview.takesFineTune(m), let type = PromptPreview.nodeType(m),
              let family = RemoteNodes.libraryFamilies[type], e.family == family else { return false }
        return [.sdxl, .sdxlPony, .sdxlIllustrious].contains(m) ? PromptModel.sdxl(baseModel: e.baseModel) == m : true
    }

    /// The picture models a fine-tune runs on (the first, for the agent's instructions).
    package static func fineTuneModels(_ e: LibraryEntry) -> [PromptModel] { PromptModel.allCases.filter { fineTuneFits(e, $0) } }

    /// The fine-tune a picture draft on `m` uses: the host's pinned one when it runs on `m` (over the agent's), else
    /// the agent's own; and what the result says about the pin.
    @MainActor
    package static func draftVariant(_ host: PromptToolHost, _ args: ToolArgs, model m: PromptModel) -> (variant: String, note: String) {
        let own = args.string("variant") ?? ""
        guard let id = host.pinnedFineTune else { return (own, "") }
        guard let e = host.app?.loraLibrary?.item(id) else { return (own, " The chat's pinned fine-tune \(id) isn't in the library any more.") }
        guard fineTuneFits(e, m) else {
            let on = fineTuneModels(e).map(\.rawValue).joined(separator: ", ")
            return (own, " The chat's pinned fine-tune \(e.title) runs on \(on.isEmpty ? "no draft model" : on), not \(m.rawValue): left out.")
        }
        return (e.id, " The chat's pinned fine-tune: \(e.title)" + (own.isEmpty || own == e.id ? "." : " (in place of \(own))."))
    }

    /// A video draft's speed: the agent's `fast`/`fastest`, unless the chat pins one. Fastest is MiniMax H3's only;
    /// Wan and LTX run a Fastest pin Fast.
    package static func videoSpeed(fast: Bool, fastest: Bool, pinned: ClipSpeed?, model m: PromptModel) -> (fast: Bool, fastest: Bool) {
        guard let pinned else { return (fast, fastest) }
        return (pinned.fast, pinned == .fastest && m == .minimaxVideo)
    }

    /// What a video draft's result says about the pinned speed.
    package static func speedNote(_ pinned: ClipSpeed?, model m: PromptModel) -> String {
        guard let pinned else { return "" }
        if pinned == .fastest && m != .minimaxVideo { return " The chat's pinned speed: Fastest (MiniMax H3 only; ran Fast)." }
        return " The chat's pinned speed: \(pinned.title)."
    }

    /// What a draft's result says about the pinned LoRAs.
    static func pinnedNote(_ used: [String], _ skipped: [String]) -> String {
        var s = ""
        if !used.isEmpty { s += " The chat's pinned LoRAs: \(used.joined(separator: ", "))." }
        if !skipped.isEmpty { s += " Left out: \(skipped.joined(separator: "; "))." }
        return s
    }

    /// The picked LoRAs' trigger words, from the library.
    @MainActor
    static func triggerWords(_ host: PromptToolHost, _ loras: [(id: String, strength: Double)]) -> [String] {
        var words: [String] = []
        for l in loras { for w in host.app?.loraLibrary?.item(l.id)?.triggerWords ?? [] where !words.contains(w) { words.append(w) } }
        return words
    }

    /// The prompt from a spec (through `PromptWriter`) or as given, with the age guard: refused on a youth term,
    /// `AgeGuard.negative` in the negative where the model reads one.
    static func write(_ args: ToolArgs, model m: PromptModel, triggerWords: [String]) throws -> WrittenPrompt {
        if let spec = args.raw["spec"] as? [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: spec)
            let json = try JSONDecoder().decode(LLMClient.JSONValue.self, from: data)
            var s: PromptSpec
            do { s = try PromptEngine.spec(from: json) } catch let e as PromptEngineError { throw ToolError(e.description) }
            for w in triggerWords where !s.triggerWords.contains(w) { s.triggerWords.append(w) }
            return PromptWriter.write(s, for: m)
        }
        guard var prompt = args.string("prompt")?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
            throw ToolError("give a spec or a prompt")
        }
        let negative = args.string("negative") ?? ""
        if let why = PromptEngine.refusal([prompt]) { throw ToolError("Refused: \(why).") }
        let missing = triggerWords.filter { !prompt.lowercased().contains($0.lowercased()) }
        if !missing.isEmpty, m.dialect != .motion { prompt = missing.joined(separator: ", ") + ", " + prompt }
        return WrittenPrompt(prompt: prompt, negative: PromptEngine.guardedNegative(negative, model: m))
    }

    /// The installed models of a kind, with prices, times, their dialect and what fits them.
    @MainActor
    static func modelList(_ host: PromptToolHost, video: Bool) throws -> String {
        guard let app = host.app else { throw ToolError("the app isn't available") }
        guard let server = app.gpuServerIDs.first,
              let info = app.gpuInfo(server) else {
            throw ToolError("the GPU server isn't online")
        }
        let timings = GPUTimings.load(app.gpuTimingsURL)
        let lib = app.loraLibrary
        var out: [String] = []
        let candidates = PromptModel.allCases.filter { $0.isVideo == video && (host.fixedModel == nil || host.fixedModel == $0) }
        for m in candidates {
            guard let task = PromptPreview.task(m) ?? (video ? PromptPreview.videoTask(m, start: true) : nil), let t = info.task(task),
                  t.installed else { continue }
            let price = t.pricePerSecond ?? MovieCost.price(gpu: t.gpu) ?? 0
            let secs = video ? timings.seconds(task: task, megapixels: videoWork(m, aspect: .landscape, seconds: nil))
                : timings.seconds(task: task, megapixels: 1)
            let warm = timings.isWarm(task: task, idleSeconds: Double(info.idleSeconds ?? 120))
            var line = "- \(m.rawValue): \(m.title). \(dialect(m)). ≈ \(CostEstimate.format(secs * price)) and \(Int(secs)) s a "
                + (video ? "\(Int(PromptPreview.videoSeconds(m, asked: nil))) s clip draft" : "draft") + " on \(t.gpu)"
            line += warm ? " (loaded now)" : " (+ ≈ \(Int(timings.loadSeconds(task: task))) s to load)"
            line += m.takesNegative ? "; reads a negative" : "; no negative"
            if m.takesWeights { line += "; (word:1.3) weights work" }
            if m.drawsText { line += "; draws legible text" }
            if m == .ltx23 || m == .minimaxVideo { line += "; makes its own sound" }
            out.append(line)
            if let type = PromptPreview.nodeType(m), let family = RemoteNodes.libraryFamilies[type], let lib {
                let tunes = PromptPreview.takesFineTune(m) ? lib.models(for: family) : []
                for e in tunes {
                    let fits = m == .sdxl || m == .sdxlPony || m == .sdxlIllustrious ? PromptModel.sdxl(baseModel: e.baseModel) == m : true
                    if fits { out.append("    fine-tune \(e.id): \(e.title)" + (e.baseModel.map { " (base \($0))" } ?? "")) }
                }
                for e in lib.loras(for: family).prefix(30) {
                    out.append("    LoRA \(e.id): \(e.title)"
                               + (e.triggerWords.isEmpty ? "" : "; trigger words: \(e.triggerWords.prefix(8).joined(separator: ", "))"))
                }
            }
        }
        if out.isEmpty { return "No \(video ? "video" : "picture") models are installed on the GPU server." }
        if let c = host.characterID.flatMap({ app.charactersModel.character($0) }) {
            out.append("\nDrafts draw \(c.name) with their face reference and LoRAs on \(c.artModel.family) models.")
        } else if !video {
            let saved = app.savedCharacters()
            if !saved.isEmpty {
                out.append("\nSaved characters (pass `character` to draft to draw one with their face, LoRAs and fine-tune):")
                for c in saved {
                    let models = PromptsModel.characterModels(c.artModel.family).map(\.rawValue).sorted().joined(separator: ", ")
                    out.append("- \(c.name): draws on \(models)" + (c.loras.isEmpty ? "" : "; \(c.loras.count) own LoRAs"))
                }
            }
        }
        return "Installed \(video ? "video" : "picture") models (pick by `model`):\n" + out.joined(separator: "\n")
    }

    static func dialect(_ m: PromptModel) -> String {
        switch m.dialect {
        case .tags: "Reads tags"
        case .sentences: "Reads sentences"
        case .narrative: "Reads one detailed paragraph"
        case .motion: "Reads a paragraph of what moves"
        }
    }

    /// The saved character a draft names (nil: none named), checked against the draft's model.
    @MainActor
    static func character(_ app: PromptsModel, _ name: String?, model m: PromptModel) throws -> CharactersModel.Companion? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let saved = app.savedCharacters()
        guard let c = saved.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            let names = saved.map(\.name)
            throw ToolError("there's no saved character called \(name)"
                            + (names.isEmpty ? " (none are saved)" : "; saved: \(names.joined(separator: ", "))"))
        }
        let fits = PromptsModel.characterModels(c.artModel.family)
        guard fits.contains(m) else {
            throw ToolError("\(c.name) draws on \(fits.map(\.rawValue).sorted().joined(separator: ", ")): draft on one of those")
        }
        return c
    }

    /// A video draft's GPU work for the learned timings (megapixels × frames).
    static func videoWork(_ m: PromptModel, aspect: PromptPreview.Aspect, seconds: Double?) -> Double {
        let (w, h) = PromptPreview.videoSize(m, aspect: aspect)
        return MovieShots.work(width: w, height: h,
                               frames: PromptPreview.videoFrames(m, seconds: PromptPreview.videoSeconds(m, asked: seconds)))
    }

    /// A video draft: a short clip of the prompt (from a picture try when `start` names one), behind its cost sheet,
    /// kept in the previews folder (not the Builder's picture list). The model watches the clip itself when
    /// `uploadVideo` can send it to the LLM server; otherwise (or when the upload fails) it gets 4 of its frames.
    @MainActor
    static func videoDraft(_ host: PromptToolHost, _ args: ToolArgs, model m: PromptModel,
                           uploadVideo: (@Sendable (URL) async throws -> String)? = nil) async throws -> ToolOutput {
        guard let app = host.app else { throw ToolError("the app isn't available") }
        guard let asked = args.string("prompt"), !asked.isEmpty else { throw ToolError("missing \"prompt\"") }
        if let why = PromptEngine.refusal([asked]) { throw ToolError("Refused: \(why).") }
        let chosen = draftLoRAs(host, args, model: m)
        let prompt = withPinnedTriggers(asked, host, pinned: chosen.loras)
        let written = WrittenPrompt(prompt: prompt, negative: m.takesNegative
                                    ? PromptEngine.guardedNegative(args.string("negative") ?? "", model: m) : "")
        guard let server = app.gpuServerIDs.first else { throw ToolError("no GPU server") }
        let record = host.record
        var startTry: EngineTry?
        if let k = args.int("start"), k > 0 {
            guard let t = record.tries.first(where: { $0.n == k }), !t.model.isVideo else {
                throw ToolError("there's no picture try \(k) to start from"
                                + (record.tries.isEmpty ? " (draft the first frame on a picture model first)" : ""))
            }
            startTry = t
        }
        let start = startTry != nil
        guard let task = PromptPreview.videoTask(m, start: start) else { throw ToolError("\(m.title) isn't a video model") }
        let picked = chosen.loras
        for l in picked where app.loraLibrary?.item(l.id) == nil { throw ToolError("there's no library LoRA \(l.id)") }
        let aspect = host.aspect ?? args.string("aspect").flatMap(PromptPreview.Aspect.init(rawValue:)) ?? startTry?.aspect ?? .landscape
        let seconds = PromptPreview.videoSeconds(m, asked: (args.raw["seconds"] as? Double) ?? (args.raw["seconds"] as? Int).map(Double.init))
        let seed = PromptTools.seed(args.int("seed"))
        let variant = args.string("variant") ?? ""
        // Video drafts (Wan, LTX, H3): Fast unless the agent asks for Quality.
        let (fast, fastest) = videoSpeed(fast: args.raw["fast"] == nil ? true : args.bool("fast"),
                                         fastest: args.raw["fastest"] == nil ? false : args.bool("fastest"),
                                         pinned: host.pinnedVideoSpeed, model: m)
        guard let template = PromptPreview.videoTemplate(m, start: start, loras: picked.count, fast: fast,
                                                         fastest: fastest) else {
            throw ToolError("\(m.title) can't be drafted")
        }
        var values = PromptPreview.videoValues(written, model: m, seed: seed, aspect: aspect, seconds: seconds, server: server,
                                               fineTune: variant.isEmpty ? nil : variant, start: startTry?.file)
        values.merge(PromptPreview.loraValues(picked)) { $1 }

        // The cost sheet: the learned timings for this size and length, plus the load when the model isn't up.
        await app.testServer(server)
        guard let info = app.gpuInfo(server) else { throw ToolError("the GPU server isn't online") }
        guard let t = info.task(task), t.installed else { throw ToolError("\(m.title) (\(task)) isn't installed on the GPU server") }
        let price = t.pricePerSecond ?? MovieCost.price(gpu: t.gpu) ?? 0
        let timings = GPUTimings.load(app.gpuTimingsURL)
        let work = videoWork(m, aspect: aspect, seconds: seconds)
        let timing = GPUTimings.timingTask(task, fast: fast, fastest: fastest && m == .minimaxVideo)
        let warm = timings.isWarm(task: task, idleSeconds: Double(info.idleSeconds ?? 120))
        var gpuSeconds = timings.seconds(task: timing, megapixels: work)
        if !warm { gpuSeconds += timings.loadSeconds(task: timing) }
        let n = (record.tries.map(\.n).max() ?? 0) + 1
        let (w, h) = PromptPreview.videoSize(m, aspect: aspect)
        var notes = ["The prompt engine's try \(n): a \(Self.secondsText(seconds)) draft at about \(w)×\(h)"
                     + (startTry.map { ", animating try \($0.n)" } ?? ", from the prompt alone") + ".",
                     "Billing is per GPU second; the GPU stays up a little after the job."]
        if !warm { notes.append("\(m.title) isn't loaded: the first clip includes about \(Int(timings.loadSeconds(task: timing))) s of loading.") }
        if record.llmUSD > 0 { notes.append("The engine's language model has used \(CostEstimate.format(record.llmUSD)) so far.") }
        let estimate = CostEstimate(title: "Draft try \(n) on \(m.title)",
                                    lines: [CostEstimate.Line(label: "\(m.title) clip, \(Self.secondsText(seconds))" + (warm ? "" : " (cold start)"),
                                                              count: 1, gpu: t.gpu, seconds: gpuSeconds, usd: gpuSeconds * price)],
                                    notes: notes)
        record.status = "Try \(n): waiting for the cost sheet"
        guard try await host.approve(estimate) else {
            record.status = "Try \(n) declined"
            return ToolOutput("The user declined the cost sheet for try \(n): nothing ran. Stop drafting and say what you have so far.")
        }
        record.status = "Drafting try \(n)…"
        let started = Date()
        let (outputs, jobs) = try await app.runHeadlessGraph(template: template, render: MovieArt.Render(values: values, unusedPictures: []),
                                                             title: "Prompt engine try \(n)", progress: { record.status = "Try \(n): \($0)" })
        let cost = app.recordGPUJobs(jobs, work: work)
        guard let made = outputs.files.first(where: { $0.kind == "video" })?.url else { throw ToolError("the job made no clip") }
        try FileManager.default.createDirectory(at: app.promptPreviewFolder, withIntermediateDirectories: true)
        let url = app.promptPreviewFolder.appendingPathComponent("prompt-clip-\(UUID().uuidString.prefix(8).lowercased())."
                                                                  + (made.pathExtension.isEmpty ? "mp4" : made.pathExtension))
        try FileManager.default.copyItem(at: made, to: url)
        record.tries.append(EngineTry(n: n, model: m, prompt: written.prompt, negative: written.negative,
                                      loras: picked.map { l in EngineLoRA(id: l.id, strength: l.strength,
                                                                          triggerWords: app.loraLibrary?.item(l.id)?.triggerWords ?? []) },
                                      seed: seed, aspect: aspect, fast: fast, variant: variant, file: url.path, costUSD: cost,
                                      seconds: Date().timeIntervalSince(started), start: startTry?.file))
        record.lastDrafted = m
        record.gpuUSD += cost ?? 0
        record.status = "Try \(n): looking"
        let length = await MovieComposer.duration(of: url).map { String(format: "%.1f s", $0) } ?? Self.secondsText(seconds)
        var text = "Try \(n): a \(length) clip, seed \(seed), \(CostEstimate.format(cost ?? 0)), saved as \(url.path)."
            + pinnedNote(chosen.pinned, chosen.skipped) + speedNote(host.pinnedVideoSpeed, model: m)
        var videos: [String] = []
        var frames: [String] = []
        var unsent: String?
        if let uploadVideo {
            do { videos = [try await uploadVideo(url)] } catch { unsent = String(describing: error) }
        }
        if !videos.isEmpty {
            text += " The clip follows as a video: watch it whole and check the motion (does what the prompt asks actually "
                + "happen, smoothly?), the people staying the same, and anything broken."
        } else {
            frames = await MediaFrames.video(url, at: MediaFrames.judgeFractions).compactMap { MediaFrames.dataURL($0, maxSide: 1024) }
            guard !frames.isEmpty else {
                return ToolOutput("Try \(n) is made (\(url.lastPathComponent)) but its frames couldn't be read.", isError: true)
            }
            if let unsent { text += " (The clip couldn't be sent as a video: \(unsent).)" }
            text += " 4 frames follow (\(MediaFrames.judgeFractionsText)): check the motion between them, the people staying the "
                + "same, and anything broken."
        }
        if m == .ltx23 || m == .minimaxVideo {
            text += " The clip has sound you can't hear: if the sound matters, ask the user to listen to it."
        }
        if !record.checklist.isEmpty { text += "\nCheck it against the checklist:\n" + record.checklist.map { "- \($0)" }.joined(separator: "\n") }
        return ToolOutput(text, images: frames, videos: videos, attachments: [url])
    }

    static func secondsText(_ s: Double) -> String { s == s.rounded() ? "\(Int(s)) s" : String(format: "%.1f s", s) }

    /// One draft: the cost sheet, then the picture through the Prompt Builder's preview path (character face and
    /// LoRAs included), kept with the builder's previews.
    @MainActor
    static func draft(_ host: PromptToolHost, _ args: ToolArgs,
                      uploadVideo: (@Sendable (URL) async throws -> String)? = nil) async throws -> ToolOutput {
        guard let app = host.app else { throw ToolError("the app isn't available") }
        let m = try model(args)
        try checkFixed(host, m)
        if m.isVideo { return try await videoDraft(host, args, model: m, uploadVideo: uploadVideo) }
        guard PromptPreview.nodeType(m) != nil else { throw ToolError("\(m.title) can't be drafted") }
        guard let asked = args.string("prompt"), !asked.isEmpty else { throw ToolError("missing \"prompt\"") }
        if let why = PromptEngine.refusal([asked]) { throw ToolError("Refused: \(why).") }
        let chosen = draftLoRAs(host, args, model: m)
        let prompt = withPinnedTriggers(asked, host, pinned: chosen.loras)
        let written = WrittenPrompt(prompt: prompt, negative: PromptEngine.guardedNegative(args.string("negative") ?? "", model: m))
        guard let server = app.gpuServerIDs.first else { throw ToolError("no GPU server") }

        var d = PromptBuilderDraft()
        d.model = m
        d.isPerson = false
        d.characterID = try host.characterID ?? character(app, args.string("character"), model: m)?.id
        d.loras = chosen.loras.map {
            PromptBuilderLoRA(id: $0.id, strength: $0.strength, triggerWords: app.loraLibrary?.item($0.id)?.triggerWords ?? [])
        }
        let tune = draftVariant(host, args, model: m)
        d.variant = tune.variant
        d.aspect = host.aspect ?? args.string("aspect").flatMap(PromptPreview.Aspect.init(rawValue:)) ?? .portrait
        d.seed = PromptTools.seed(args.int("seed"))
        d.fast = args.bool("fast")
        for l in d.loras where app.loraLibrary?.item(l.id) == nil { throw ToolError("there's no library LoRA \(l.id)") }

        let record = host.record
        let n = (record.tries.map(\.n).max() ?? 0) + 1
        await app.testServer(server)
        let price = app.promptPreviewEstimate(d, written: written)
        let task = app.previewTask(d) ?? m.rawValue
        var gpu = "GPU"
        if let info = app.gpuInfo(server) { gpu = info.task(task)?.gpu ?? gpu }
        var notes = ["The prompt engine's try \(n). Billing is per GPU second; the GPU stays up a little after the job."]
        if record.llmUSD > 0 { notes.append("The engine's language model has used \(CostEstimate.format(record.llmUSD)) so far.") }
        if price == nil { notes.append("The price isn't known: the server didn't give one for \(task).") }
        let estimate = CostEstimate(title: "Draft try \(n) on \(m.title)",
                                    lines: [CostEstimate.Line(label: "\(m.title) picture" + (price?.warm == false ? " (cold start)" : ""),
                                                              count: 1, gpu: gpu, seconds: price?.seconds ?? 0, usd: price?.usd ?? 0)],
                                    notes: notes)
        record.status = "Try \(n): waiting for the cost sheet"
        guard try await host.approve(estimate) else {
            record.status = "Try \(n) declined"
            guard host.usesFinish else {
                return ToolOutput("The user declined the cost sheet for try \(n): nothing ran. Stop drafting and say what you have so far.")
            }
            return ToolOutput("The user declined the cost sheet for try \(n): nothing ran. Call finish now with the best try so far"
                              + (record.tries.isEmpty ? " (there is none: finish with best 0)." : "."))
        }
        record.status = "Drafting try \(n)…"
        let started = Date()
        let (template, render, _) = try await app.previewJob(d, server: server, written: written)
        let (outputs, jobs) = try await app.runHeadlessGraph(template: template, render: render, title: "Prompt engine try \(n)",
                                                             progress: { record.status = "Try \(n): \($0)" })
        let shot = try app.keepPreview(d, written: written, outputs: outputs, jobs: jobs)
        let url = app.promptPreviewURL(shot)
        let t = EngineTry(n: n, model: m, prompt: written.prompt, negative: written.negative,
                          loras: d.loras.map { EngineLoRA(id: $0.id, strength: $0.strength, triggerWords: $0.triggerWords) },
                          seed: d.seed, aspect: d.aspect, fast: d.fast, variant: d.variant, file: url.path,
                          costUSD: shot.costUSD, seconds: Date().timeIntervalSince(started))
        record.tries.append(t)
        record.lastDrafted = m
        record.gpuUSD += shot.costUSD ?? 0
        record.status = "Try \(n): looking"
        guard let image = MediaFrames.image(url), let data = MediaFrames.dataURL(image, maxSide: 1024) else {
            return ToolOutput("Try \(n) is made (\(url.lastPathComponent)) but its picture couldn't be read.", isError: true)
        }
        let checklist = record.checklist.isEmpty ? "" : "\nCheck it against the checklist:\n" + record.checklist.map { "- \($0)" }.joined(separator: "\n")
        return ToolOutput("Try \(n): seed \(d.seed), \(CostEstimate.format(shot.costUSD ?? 0)), saved as \(url.path).\(pinnedNote(chosen.pinned, chosen.skipped))\(tune.note) The picture follows. Look at it closely, then call verdict." + checklist,
                          images: [data])
    }
}
