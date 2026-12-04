import AIStudioAppCore
import Agent
import CharacterCore
import Foundation
import LLMClient
import GraphRuntime
import MovieCore
import NodesRemote
import PromptStudio

extension SmokeTest {
    /// `--smoke-prompt-engine-fake <url>`: against a GPU server run with `AISTUDIO_FAKE_MODELS=1`, a scripted model
    /// drives the prompt tools: checklist, models, rules, write (with the age guard's refusal), two drafts behind cost
    /// sheets the test presses, verdicts and finish; then a second run whose sheet is declined ends with no try.
    static func runPromptEngineFake(_ model: AppModel, url: String) async -> Bool {
        var ok = true
        func say(_ s: String) { print("[smoke-prompt-engine] \(s)"); fflush(stdout) }
        func check(_ good: Bool, _ what: String) { if good { say("ok \(what)") } else { say("FAIL \(what)"); ok = false } }

        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("FAIL server not reachable"); return false }
        let key = LLMKey(serverID: conn.id, modelID: "scripted")

        // The pure side: rules for every model, warnings, the guard.
        check(PromptModel.allCases.allSatisfy { PromptEngine.rules(for: $0).contains("###") }, "the rule book has every model's section")
        check(PromptEngine.warnings(prompt: "a photo", negative: "blurry", model: .flux).contains { $0.contains("no negative") },
              "FLUX's negative is flagged")

        for decline in [false, true] {
            // Right after launch nothing has checked the server yet: draft_models checks it itself.
            if !decline { model.connections.status[conn.id] = .unknown }
            let s = PromptEngineSession(app: model.promptsModel, idea: "a woman standing in a sunlit kitchen, whole body in frame", llm: key)
            let script = ScriptedEngineModel()
            s.clientOverride = script
            s.start()
            var sheets = 0
            let deadline = Date().addingTimeInterval(120)
            while s.running || s.record.result == nil, Date() < deadline {
                if let g = model.promptEngineGate {
                    sheets += 1
                    model.promptEngineGate = nil
                    if !decline { g.run() }
                    say("cost sheet \(sheets): \(g.estimate.title) ≈ \(CostEstimate.format(g.estimate.usd)) → \(decline ? "Cancel" : "Run")")
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            await s.wait()
            for step in s.steps { say("  step: \(step)") }
            let r = s.record
            if decline {
                check(sheets == 1 && r.tries.isEmpty, "a declined sheet draws nothing")
                check(r.result != nil && r.result?.best == nil, "the run ends with no try")
            } else {
                check(r.checklist.count == 3, "the checklist is set")
                check(script.modelList.contains("SDXL") && !script.modelList.contains("isn't online"),
                      "draft_models checks a server nothing has checked yet (\(script.modelList.prefix(60)))")
                check(script.refusedYouth, "write_prompt refuses a youth term")
                check(script.wrotePrompt.contains("adult") && script.wrotePrompt.contains("full body"),
                      "write_prompt lays out the spec with an adult subject")
                check(sheets == 2 && r.tries.count == 2, "two drafts, each behind a cost sheet")
                check(r.tries.allSatisfy { FileManager.default.fileExists(atPath: $0.file) }, "the drafts are saved")
                check(r.tries.allSatisfy { $0.negative.contains("underage") }, "the drafts' negatives carry the age guard")
                check(r.verdicts.map(\.pass) == [false, true], "verdicts recorded")
                check(r.result?.best?.n == 2, "finished with try 2")
                check(script.sawImage, "the model was shown the draft")
                for t in r.tries { model.promptsModel.deletePromptPreview(model.promptsModel.promptPreviews().first { model.promptsModel.promptPreviewURL($0).path == t.file }!) }
            }
        }
        // The Prompt Engine node: inside a headless graph (whose gate it lets go of while the engine's drafts run),
        // the scripted engine with SDXL fixed, landscape drafts, two cost sheets, its outputs feeding Cloud SDXL; the
        // same graph again reuses the result.
        check(PromptEngineNode.targets == PromptModel.allCases.map(\.rawValue), "the node's targets are the engine's models")
        model.promptEngineNodeClient = ScriptedEngineModel()
        defer { model.promptEngineNodeClient = nil }
        let nodeGraph = Graph(nodes: [
            GraphNode(id: "engine", type: "PromptEngine", inputs: [
                "idea": .value(.string("a woman standing in a sunlit kitchen, whole body in frame")), "target": .value(.string("sdxl")),
                "character": .value(.string("")), "aspect": .value(.string("landscape")),
            ]),
            GraphNode(id: "sdxl", type: "RemoteSDXL", inputs: [
                "prompt": .link(node: "engine", output: "prompt"), "negative": .link(node: "engine", output: "negative"),
                "loras": .link(node: "engine", output: "loras"), "seed": .link(node: "engine", output: "seed"),
                "model": .link(node: "engine", output: "model"), "server": .value(.string("")),
            ]),
            GraphNode(id: "out", type: "PreviewImage", inputs: ["image": .link(node: "sdxl", output: "image")]),
        ])
        check(model.validationError(of: nodeGraph) == nil, "the node's graph is valid (\(model.validationError(of: nodeGraph) ?? ""))")
        for pass in 1...2 {
            final class Seen { var session: PromptEngineSession?; var sheets = 0 }
            let seen = Seen()
            let presser = Task { @MainActor in
                while !Task.isCancelled {
                    if seen.session == nil { seen.session = model.promptEngineNodeSession }
                    if let g = model.promptEngineGate { model.promptEngineGate = nil; seen.sheets += 1; g.run() }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            let template = MovieTemplate(name: "engine node", graph: nodeGraph, slots: [:])
            do {
                let (outputs, jobs) = try await model.runHeadlessGraph(template: template, render: MovieArt.Render(values: [:], unusedPictures: []),
                                                                       title: "Prompt Engine node smoke")
                presser.cancel()
                if pass == 1 {
                    check(seen.sheets == 2 && seen.session?.record.tries.count == 2, "the node's run drafted twice, each behind a sheet")
                    check(seen.session?.fixedModel == .sdxl && seen.session?.record.tries.allSatisfy { $0.aspect == .landscape } == true,
                          "with the node's model and aspect")
                    check(outputs.contains { $0.kind == .image } && jobs.count == 1, "Cloud SDXL rendered the engine's prompt (\(jobs.count) jobs)")
                    check(model.promptEngineNodeSession == nil, "the run is over")
                    for t in seen.session?.record.tries ?? [] {
                        if let p = model.promptsModel.promptPreviews().first(where: { model.promptsModel.promptPreviewURL($0).path == t.file }) { model.promptsModel.deletePromptPreview(p) }
                    }
                } else {
                    check(seen.sheets == 0 && jobs.isEmpty && outputs.contains { $0.kind == .image }, "the same graph again reuses the result")
                }
            } catch {
                presser.cancel()
                check(false, "the node's graph ran (\(error.localizedDescription))")
            }
        }
        if let preset = model.presets.first(where: { $0.id == "cloud-prompt-engine" }) {
            check(model.validationError(of: preset.graph) == nil && preset.graph.nodes.contains { $0.type == "PromptEngine" },
                  "the cloud-prompt-engine preset loads and is valid")
        } else {
            check(false, "the cloud-prompt-engine preset is bundled")
        }
        say(ok ? "PASS" : "FAILED")
        return ok
    }

    /// `--smoke-prompt-engine "<idea>" [--engine-llm <model id>] [--engine-model <prompt model>]
    /// [--engine-auto-run] [--smoke-real-out <dir>]`: a real run on the first saved GPU server. Without
    /// `--engine-auto-run` it stops at the first cost sheet; with it, every sheet is pressed (only after the user
    /// approved the spend). Prints the steps, tries, verdicts and costs, and copies the drafts to the out folder.
    static func runPromptEngineReal(_ model: AppModel, idea: String) async -> Bool {
        func say(_ s: String) { print("[smoke-prompt-engine] \(s)"); fflush(stdout) }
        guard let server = await savedGPUServer(model) else { say("no saved GPU server with a token"); return false }
        await model.llm.refresh(server)
        let wanted = argument("--engine-llm") ?? "qwen3.8-27b-abliterated-nvfp4"
        let key = LLMKey(serverID: server, modelID: wanted)
        guard model.llm.model(key)?.installed == true else { say("\(wanted) isn't installed"); return false }
        let fixed = argument("--engine-model").flatMap(PromptModel.init(rawValue:))
        let s = PromptEngineSession(app: model.promptsModel, idea: idea, fixedModel: fixed, llm: key)
        s.autoRun = CommandLine.arguments.contains("--engine-auto-run")
        s.start()
        let started = Date()
        var lastStatus = "", lastSteps = 0
        while s.running || s.record.result == nil {
            if s.record.status != lastStatus { lastStatus = s.record.status; say("status: \(lastStatus)") }
            while lastSteps < s.steps.count { say("step: \(s.steps[lastSteps])"); lastSteps += 1 }
            if let g = model.promptEngineGate {
                say("cost sheet: \(g.estimate.title) ≈ \(CostEstimate.format(g.estimate.usd)); stopping (no --engine-auto-run)")
                model.promptEngineGate = nil
            }
            if Date().timeIntervalSince(started) > 3600 { say("an hour passed: stopping"); s.stop() }
            try? await Task.sleep(for: .milliseconds(300))
        }
        await s.wait()
        let r = s.record
        say("checklist: \(r.checklist.joined(separator: " | "))")
        let out = argument("--smoke-real-out").map { URL(fileURLWithPath: $0) }
        if let out { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        for t in r.tries {
            let v = r.verdict(t.n)
            say("try \(t.n) [\(t.model.rawValue), seed \(t.seed), \(CostEstimate.format(t.costUSD ?? 0))]: \(v.map { $0.pass ? "PASS" : "fail: \($0.issues.joined(separator: "; ")) → \($0.change)" } ?? "no verdict")")
            say("  prompt: \(t.prompt)")
            if !t.negative.isEmpty { say("  negative: \(t.negative)") }
            if let out {
                try? FileManager.default.copyItem(at: URL(fileURLWithPath: t.file),
                                                  to: out.appendingPathComponent("try-\(t.n)." + (t.file as NSString).pathExtension))
            }
        }
        say("result: try \(r.result?.best?.n.description ?? "none") — \(r.result?.notes ?? "")")
        if !s.reply.isEmpty { say("reply: \(s.reply)") }
        if let e = s.error { say("error: \(e)") }
        say(String(format: "spent: GPU $%.3f, LLM $%.3f, %.0f s", r.gpuUSD, r.llmUSD, Date().timeIntervalSince(started)))
        return s.error == nil
    }
}

extension SmokeTest {
    /// The user's first saved GPU server, added to this automated run (which starts with none; its token stays in
    /// memory), once it answers.
    static func savedGPUServer(_ model: AppModel) async -> String? {
        guard let data = try? Data(contentsOf: ConnectionStore.defaultFileURL),
              let saved = try? JSONDecoder().decode([ServerConnection].self, from: data),
              let conn = saved.first(where: { $0.kind == .gpu }), let token = ConnectionToken.read(conn.id) else { return nil }
        model.connections.save(conn, token: token)
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { return nil }
        return conn.id
    }

    /// `--smoke-engine-judge <folder> [--engine-llm <model id>]`: shows the engine's LLM each PNG in the folder and
    /// asks the checklist questions (people, standing, feet in frame, the lowest body part shown), to see how well it
    /// judges framing. One request per picture, no tools; prints the answers and the cost.
    static func runEngineJudge(_ model: AppModel, folder: String) async -> Bool {
        func say(_ s: String) { print("[engine-judge] \(s)"); fflush(stdout) }
        guard let server = await savedGPUServer(model) else { say("no saved GPU server with a token"); return false }
        await model.llm.refresh(server)
        let id = argument("--engine-llm") ?? "qwen3.8-27b-abliterated-nvfp4"
        guard let client = model.llm.client(server), model.llm.model(LLMKey(serverID: server, modelID: id))?.installed == true
        else { say("\(id) isn't installed"); return false }
        let dir = URL(fileURLWithPath: folder)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let question = """
        Look at this picture and answer with only JSON: {"people": number of people, "standing": true/false, \
        "feet_in_frame": true if both feet (or shoes) are fully inside the picture, "lowest_visible": the lowest body \
        part that is visible, "framing": "close-up" / "head and shoulders" / "waist up" / "thighs up" / "knees up" / \
        "full body"}.
        """
        var total = 0.0
        let started = Date()
        for f in files {
            guard let image = MediaFrames.image(f), let data = GraphHelper.dataURL(image, maxSide: 1024) else {
                say("\(f.lastPathComponent): can't read"); continue
            }
            var req = ChatRequest(model: id, messages: [ChatMessage(role: .user, parts: [.image(url: data), .text(question)])])
            req.maxTokens = 2000
            req.temperature = 0.2
            var acc = ReplyAccumulator()
            let t0 = Date()
            do {
                for try await e in client.chat.stream(req) { acc.add(e) }
            } catch {
                say("\(f.lastPathComponent): \(error.localizedDescription)"); return false
            }
            total += acc.stats?.costUSD ?? 0
            let answer = acc.content.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            say(String(format: "%@ (%.0f s): %@", f.deletingPathExtension().lastPathComponent, Date().timeIntervalSince(t0), answer))
        }
        say(String(format: "spent: LLM $%.3f in %.0f s", total, Date().timeIntervalSince(started)))
        return true
    }
}

/// The fake-server smoke's model: one tool call per turn, in the engine's order, reading the last tool result.
final class ScriptedEngineModel: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var _refused = false, _wrote = "", _sawImage = false, _models = ""
    var refusedYouth: Bool { lock.withLock { _refused } }
    /// draft_models' answer.
    var modelList: String { lock.withLock { _models } }
    var wrotePrompt: String { lock.withLock { _wrote } }
    var sawImage: Bool { lock.withLock { _sawImage } }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let tools = request.messages.filter { $0.role == .tool }
        let last = tools.last?.text ?? ""
        let image = request.messages.last.map { $0.role == .user && $0.parts.contains { if case .image = $0 { true } else { false } } } ?? false
        lock.withLock {
            if image { _sawImage = true }
            if tools.count == 2 { _models = last }
            if tools.count == 4 { _refused = last.contains("Refused") }
            if tools.count == 5 { _wrote = last }
        }
        let spec: [String: Any] = ["subject": "a 30-year-old woman", "pronoun": "she", "shot": "full body",
                                   "action": "standing", "place": "a sunlit kitchen"]
        let prompt = "a 30-year-old adult woman standing in a sunlit kitchen, full body, head to toe"
        let steps: [(String, [String: Any])] = [
            ("set_checklist", ["items": ["whole body in frame", "one person", "sunlit kitchen"]]),
            ("draft_models", ["kind": "image"]),
            ("model_rules", ["model": "sdxl"]),
            ("write_prompt", ["model": "sdxl", "prompt": "a teen girl in a kitchen"]),
            ("write_prompt", ["model": "sdxl", "spec": spec]),
            ("draft", ["model": "sdxl", "prompt": prompt, "negative": "blurry", "seed": 1]),
            ("verdict", ["attempt": 1, "pass": false, "issues": ["cut at the knees"], "change": "another seed"]),
            ("draft", ["model": "sdxl", "prompt": prompt, "negative": "blurry", "seed": 2]),
            ("verdict", ["attempt": 2, "pass": true]),
            ("finish", ["best": 2, "notes": "the second seed framed the whole body"]),
        ]
        let declined = last.contains("declined")
        return AsyncThrowingStream { c in
            if declined {
                c.yield(.toolCall(index: 0, id: "s\(tools.count)", name: "finish", arguments: #"{"best":0,"notes":"declined"}"#))
            } else if tools.count < steps.count, !last.hasPrefix("Finished") {
                let (name, args) = steps[tools.count]
                let json = String(data: (try? JSONSerialization.data(withJSONObject: args)) ?? Data(), encoding: .utf8) ?? "{}"
                c.yield(.toolCall(index: 0, id: "s\(tools.count)", name: name, arguments: json))
            } else {
                c.yield(.content("Chose try 2: its framing shows the whole body."))
            }
            c.finish()
        }
    }
}

/// The prompt tools' host for `--smoke-prompt-draft`: prints each cost sheet and presses Run only with
/// `--engine-auto-run` (after the user approved the spend).
@MainActor
final class HarnessPromptHost: PromptToolHost {
    weak var app: PromptsModel?
    let record = PromptEngineRecord()
    let fixedModel: PromptModel? = nil
    let characterID: UUID? = nil
    let autoRun: Bool
    init(app: AppModel, autoRun: Bool) { self.app = app.promptsModel; self.autoRun = autoRun }
    func approve(_ estimate: CostEstimate) async throws -> Bool {
        print("[smoke-prompt-draft] cost sheet: \(estimate.title) ≈ \(CostEstimate.format(estimate.usd))"
              + estimate.lines.map { " | \($0.label) on \($0.gpu)" }.joined()
              + (autoRun ? "" : "; stopping (no --engine-auto-run)"))
        fflush(stdout)
        return autoRun
    }
}

extension SmokeTest {
    /// `--smoke-prompt-draft '<JSON array of draft arguments>' [--engine-auto-run] [--smoke-real-out <dir>]`: the
    /// prompt tools' `draft`, call after call on one record, on the first saved GPU server, in this run's throwaway
    /// library. A call naming a `character` gets a saved character of that name first, on the call's model family.
    static func runPromptDraftReal(_ model: AppModel, calls json: String) async -> Bool {
        func say(_ s: String) { print("[smoke-prompt-draft] \(s)"); fflush(stdout) }
        guard let calls = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]], !calls.isEmpty else {
            say("give a JSON array of draft arguments"); return false
        }
        guard await savedGPUServer(model) != nil else { say("no saved GPU server with a token"); return false }
        for call in calls {
            guard let name = call["character"] as? String, model.promptsModel.savedCharacters().allSatisfy({ $0.name != name }) else { continue }
            let family: ArtModel.Family = switch call["model"] as? String {
            case "chroma": .chroma
            case "minimaxImage": .minimax
            default: .sdxl
            }
            var c = AppModel.Companion(name: name, age: 29, gender: "woman", look: "shoulder-length auburn hair, green eyes, freckles")
            c.artModel = ArtModel(family: family)
            guard model.charactersModel.saveCharacter(c).isEmpty else { say("couldn't save \(name)"); return false }
            model.charactersModel.reloadCharacters()
            say("saved character \(name) on \(family.rawValue)")
        }
        let host = HarnessPromptHost(app: model, autoRun: CommandLine.arguments.contains("--engine-auto-run"))
        let tools = Dictionary(uniqueKeysWithValues: PromptTools.tools(host, finish: false).map { ($0.name, $0) })
        let ctx = ToolContext(root: model.library.root)
        let out = argument("--smoke-real-out").map { URL(fileURLWithPath: $0) }
        if let out { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        var ok = true
        for (i, call) in calls.enumerated() {
            ctx.callID = "draft_\(i + 1)"
            let started = Date()
            do {
                let args = try ToolArgs(json: String(data: try JSONSerialization.data(withJSONObject: call), encoding: .utf8) ?? "{}")
                let r = try await tools["draft"]!.run(args, ctx)
                say("call \(i + 1) (\(String(format: "%.1f", Date().timeIntervalSince(started))) s): \(r.text.prefix(300))")
                say("  images back: \(r.images.count)")
                if r.isError { ok = false }
            } catch {
                say("call \(i + 1) failed: \(error.localizedDescription)")
                ok = false
            }
        }
        for t in host.record.tries {
            say("try \(t.n) [\(t.model.rawValue), seed \(t.seed), \(CostEstimate.format(t.costUSD ?? 0)), \(String(format: "%.0f", t.seconds ?? 0)) s]: \(t.file)")
            if let out {
                try? FileManager.default.copyItem(at: URL(fileURLWithPath: t.file),
                                                  to: out.appendingPathComponent("try-\(t.n)." + (t.file as NSString).pathExtension))
            }
        }
        if let p = model.promptsModel.promptPreviews().first { say("newest preview drew a character: \(model.promptsModel.previewCharacter(p.draft)?.name ?? "no")") }
        return ok
    }
}

extension SmokeTest {
    /// `--smoke-prompt-engine-node "<idea>" [--engine-model <target>] [--engine-auto-run] [--smoke-real-out <dir>]`:
    /// the Prompt Engine node into Cloud SDXL (or the target's own picture node) on the first saved GPU server, run
    /// headless with the real engine. Without `--engine-auto-run` the first cost sheet is printed and declined.
    static func runPromptEngineNodeReal(_ model: AppModel, idea: String) async -> Bool {
        func say(_ s: String) { print("[smoke-engine-node] \(s)"); fflush(stdout) }
        guard await savedGPUServer(model) != nil else { say("no saved GPU server with a token"); return false }
        let target = argument("--engine-model").flatMap(PromptModel.init(rawValue:)) ?? .sdxl
        guard let type = PromptPreview.nodeType(target) else { say("pick a picture model as the target"); return false }
        let autoRun = CommandLine.arguments.contains("--engine-auto-run")
        var cloud: [String: NodeInput] = ["prompt": .link(node: "engine", output: "prompt"), "seed": .link(node: "engine", output: "seed"),
                                          "loras": .link(node: "engine", output: "loras"), "server": .value(.string("")),
                                          "width": .value(.int(832)), "height": .value(.int(1216))]
        if target.takesNegative { cloud["negative"] = .link(node: "engine", output: "negative") }
        if PromptPreview.takesFineTune(target) { cloud["model"] = .link(node: "engine", output: "model") }
        let graph = Graph(nodes: [
            GraphNode(id: "engine", type: "PromptEngine", inputs: ["idea": .value(.string(idea)), "target": .value(.string(target.rawValue)),
                                                                    "character": .value(.string("")), "aspect": .value(.string("portrait"))]),
            GraphNode(id: "cloud", type: type, inputs: cloud),
            GraphNode(id: "out", type: "PreviewImage", inputs: ["image": .link(node: "cloud", output: "image")]),
        ])
        if let e = model.validationError(of: graph) { say("invalid graph: \(e)"); return false }
        final class Seen { var session: PromptEngineSession?; var last = "" }
        let seen = Seen()
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if seen.session == nil { seen.session = model.promptEngineNodeSession }
                if let s = seen.session, s.record.status != seen.last { seen.last = s.record.status; say("status: \(seen.last)") }
                if let g = model.promptEngineGate {
                    model.promptEngineGate = nil
                    say("cost sheet: \(g.estimate.title) ≈ \(CostEstimate.format(g.estimate.usd))" + (autoRun ? "" : "; declining (no --engine-auto-run)"))
                    if autoRun { g.run() }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { watcher.cancel() }
        let started = Date()
        do {
            let (outputs, jobs) = try await model.runHeadlessGraph(template: MovieTemplate(name: "engine node", graph: graph, slots: [:]),
                                                                   render: MovieArt.Render(values: [:], unusedPictures: []),
                                                                   title: "Prompt Engine node", progress: { say("graph: \($0)") })
            let r = seen.session?.record
            say("checklist: \(r?.checklist.joined(separator: " | ") ?? "")")
            for t in r?.tries ?? [] {
                let v = r?.verdict(t.n)
                say("try \(t.n) [\(t.model.rawValue), seed \(t.seed), \(CostEstimate.format(t.costUSD ?? 0))]: "
                    + (v.map { $0.pass ? "PASS" : "fail: \($0.issues.joined(separator: "; "))" } ?? "no verdict"))
                say("  prompt: \(t.prompt)")
            }
            say("engine GPU \(CostEstimate.format(r?.gpuUSD ?? 0)), LLM \(CostEstimate.format(r?.llmUSD ?? 0)); \(target.title) render: "
                + "\(jobs.count) job(s), \(CostEstimate.format(model.recordGPUJobs(jobs) ?? 0)); \(Int(Date().timeIntervalSince(started))) s in all")
            if let out = argument("--smoke-real-out").map({ URL(fileURLWithPath: $0) }), let img = outputs.first(where: { $0.kind == .image })?.image {
                try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                try? MovieComposer.writePNG(img, to: out.appendingPathComponent("node-render.png"))
                for t in r?.tries ?? [] {
                    try? FileManager.default.copyItem(at: URL(fileURLWithPath: t.file), to: out.appendingPathComponent("try-\(t.n).png"))
                }
            }
            return outputs.contains { $0.kind == .image }
        } catch {
            say("the graph failed: \(error.localizedDescription)")
            return false
        }
    }
}
