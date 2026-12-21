import AIStudioAppCore
import AVFoundation
import Agent
import AIStudioLibrary
import CharacterCore
import Foundation
import LLMClient
import MovieCore
import MLXDiffusionCore
import NodesStandard
import PromptStudio
import ChatKit
import MGChat
import NodesRemote

extension SmokeTest {
    /// `--smoke-prompt-chat <url>`: a prompt chat against the fake GPU server (`AISTUDIO_FAKE_LLM=1
    /// AISTUDIO_FAKE_MODELS=1`), its replies played by a scripted model. The test plays the user: it sends messages,
    /// presses Run or Cancel on the cost cards, stops a reply, and reopens the chat from disk.
    static func runPromptChat(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-prompt-chat] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }

        // The GPU server and its fake LLM (the chat needs a model to talk to; the script stands in for its words).
        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }
        let llm = model.llm
        guard let client = llm.client(conn.id) else { say("no client"); return false }
        await llm.refresh(conn.id)
        var mid = llm.listings[conn.id]?.models.first { $0.repo == "fake/tiny" || $0.id == "fake/tiny" }?.id
        if mid == nil {
            guard let st = try? await client.install(LLMInstallRequest(url: "fake/tiny")) else { say("install failed"); return false }
            mid = st.id
            for _ in 0..<150 {
                await llm.refresh(conn.id)
                if llm.listings[conn.id]?.models.contains(where: { $0.id == mid && $0.installed == true }) == true { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard let mid else { say("no model"); return false }
        let key = LLMKey(serverID: conn.id, modelID: mid)
        model.chatsModel.lastChatModel = key
        let script = ScriptedPromptChat()
        model.promptChatClient = script
        defer { model.promptChatClient = nil }
        // Every draft asks first while the cards are tested (step 4b puts the cheap-draft line back).
        let defaults = AppDefaults.shared
        let savedAskOver = defaults.object(forKey: AppModel.promptAskOverKey)
        defaults.set(0.0, forKey: AppModel.promptAskOverKey)
        defer {
            if let savedAskOver { defaults.set(savedAskOver, forKey: AppModel.promptAskOverKey) }
            else { defaults.removeObject(forKey: AppModel.promptAskOverKey) }
        }

        var mia = AppModel.Companion(name: "Smoke Chat Mia", age: 30, gender: "woman")
        mia.artModel = ArtModel(family: .sdxl)
        check(model.charactersModel.saveCharacter(mia).isEmpty, "a saved character to draw")
        model.charactersModel.reloadCharacters()
        defer { model.charactersModel.deleteCharacter(mia.id) }

        // A new prompt chat: its own kind, its own section in the sidebar.
        let doc = model.newPromptChat()
        model.chatsModel.setModel(key, for: doc)
        check(doc.isPrompt && doc.isAgent && doc.mode == .acceptEdits && model.activeChatID == doc.id,
              "New Prompt Chat opens a prompt chat in front")
        doc.transcript.promptModel = PromptModel.sdxl.rawValue
        doc.transcript.promptAspect = PromptPreview.Aspect.landscape.rawValue
        doc.transcript.promptCharacterID = mia.id

        /// Sends a message and waits for the reply, answering each cost card with the next of `answers` (true: Run).
        final class Seen { var cards: [CostEstimate] = []; var waiting = false; var pending = "" }
        func send(_ text: String, answers: [Bool], stop: Bool = false) async -> Seen {
            let seen = Seen()
            model.chatsModel.sendText(doc, text)
            var left = answers
            let deadline = Date().addingTimeInterval(120)
            while doc.isStreaming, Date() < deadline {
                if let g = doc.costGate {
                    seen.cards.append(g.estimate)
                    seen.waiting = doc.status == .waiting
                    seen.pending = doc.pendingText ?? ""
                    if stop {
                        model.chatsModel.stopReply(doc)
                    } else {
                        let run = left.isEmpty ? false : left.removeFirst()
                        say("cost card: \(g.estimate.title) ≈ \(CostEstimate.format(g.estimate.usd)) → \(run ? "Run" : "Cancel")")
                        if run { g.run() }
                        doc.costGate = nil
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return seen
        }
        func draftTurns() -> [ChatTurn] {
            let ids = Set(doc.transcript.turns.flatMap(\.toolCalls).filter { $0.name == "draft" }.map(\.id))
            return doc.transcript.turns.filter { $0.role == .tool && ids.contains($0.toolCallID ?? "") }
        }
        let folder = model.chatsModel.chatStore.filesFolder(doc.id)

        // 1. A request: checklist, one draft behind its card, a verdict, a reply.
        var seen = await send("a red fox in the snow", answers: [true])
        var state = doc.promptState
        check(seen.cards.count == 1 && seen.cards.first?.title == "Draft try 1 on SDXL", "the draft waited on a cost card (\(seen.cards.first?.title ?? "none"))")
        check(seen.waiting && seen.pending.hasPrefix("Draft try 1"), "while it waits the session is waiting, saying for what (\(seen.pending))")
        check(state.tries.count == 1 && state.checklist == ["one fox", "snow"] && state.verdict(1)?.pass == true,
              "the try, checklist and verdict are saved with the chat")
        check(state.tries.first?.model == .sdxl && state.tries.first?.aspect == .landscape, "with the chat's fixed model and aspect")
        let kept = model.promptsModel.promptPreviews().first { model.promptsModel.promptPreviewURL($0).path == state.tries.first?.file }
        check(kept?.draft.characterID == mia.id, "drawn as the chat's character")
        let shots = draftTurns().first?.images ?? []
        check(shots.count == 1 && FileManager.default.fileExists(atPath: folder.appendingPathComponent(shots[0]).path),
              "the draft's picture is kept on its card in the chat")
        check(script.systemPrompt.contains("The model is fixed: sdxl") && script.systemPrompt.contains("Drafts draw Smoke Chat Mia")
              && script.systemPrompt.contains("Every draft is landscape"), "the instructions carry the chat's settings")
        check(doc.transcript.turns.last?.text == "Try 1 passes.", "the reply ends with the agent's words")
        model.chatsModel.reloadChats()
        check(model.chatSummaries.first { $0.id == doc.id }?.prompt == true, "the saved chat is listed as a prompt chat")

        // 2. A change whose card is cancelled: nothing drawn, the agent told so.
        seen = await send("make it dusk", answers: [false])
        state = doc.promptState
        check(seen.cards.count == 1 && state.tries.count == 1, "a cancelled card draws nothing")
        check(draftTurns().last?.text.contains("declined") == true && draftTurns().last?.text.contains("Stop drafting") == true,
              "the agent hears it was declined and to stop (no finish tool here)")
        check(script.systemPrompt.contains("- Try 1: sdxl"), "the next reply's instructions list the tries so far")

        // 3. Reopened from disk: the tries come back and the numbers go on; a clip from try 1 plays in the chat.
        guard let saved = model.chatsModel.chatStore.load(doc.id) else { check(false, "the chat was saved"); return false }
        let reopened = ChatDocument(transcript: saved)
        check(reopened.promptState.tries.count == 1 && reopened.promptFixedModel == .sdxl && reopened.promptAspect == .landscape,
              "reopened, the chat has its try and settings")
        doc.transcript.promptModel = nil
        doc.transcript.promptCharacterID = nil
        seen = await send("animate try 1", answers: [true])
        state = doc.promptState
        let clip = state.tries.last
        check(seen.cards.first?.title.hasPrefix("Draft try 2 on Wan") == true, "the clip is try 2 (\(seen.cards.first?.title ?? "none"))")
        check(clip?.model == .wan && clip?.start == state.tries.first?.file, "a Wan clip animating try 1")
        let files = draftTurns().last?.toolFiles ?? []
        check(files.count == 1 && files[0].hasSuffix(".mp4") && FileManager.default.fileExists(atPath: folder.appendingPathComponent(files[0]).path),
              "the clip is kept on its card and plays in the chat")
        check(draftTurns().last?.images.count == 4, "with the 4 frames the agent judged")
        if let name = files.first {
            // Its card in the chat: the first frame, the clip's shape and length (`ChatVideoCard`).
            let poster = await VideoPoster.load(folder.appendingPathComponent(name))
            check(poster.image != nil && (poster.aspect ?? 0) > 0 && (poster.seconds ?? 0) > 0,
                  "the clip's card has its first frame, shape and length (aspect \(poster.aspect ?? 0), \(poster.seconds ?? 0) s)")
            // Space in the full-window viewer plays and pauses it, from the start once it has ended.
            let playback = ViewerPlayback()
            check(!playback.toggle(), "Space does nothing without a video")
            let player = AVPlayer(url: folder.appendingPathComponent(name))
            playback.player = player
            let playing = playback.toggle() && player.rate != 0
            let paused = playback.toggle() && player.rate == 0
            for _ in 0..<40 where player.currentItem?.duration.isNumeric != true { try? await Task.sleep(for: .milliseconds(50)) }
            if let d = player.currentItem?.duration, d.isNumeric {
                await player.seek(to: d, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            let ended = player.currentTime().seconds
            let toggled = playback.toggle()
            try? await Task.sleep(for: .milliseconds(400))
            let replay = toggled && player.rate != 0
            let restarted = player.currentTime().seconds < ended - 1
            player.pause()
            check(playing && paused && replay && restarted,
                  "Space plays, pauses, and replays an ended clip from the start (\(playing) \(paused) \(replay) \(restarted), ended at \(ended) s, now \(player.currentTime().seconds) s, item \(player.currentItem?.duration.seconds ?? -1) s)")
        }

        // 4. Stop while a card waits: the card goes, the reply ends, nothing is drawn.
        seen = await send("one more", answers: [], stop: true)
        check(seen.cards.count == 1 && doc.costGate == nil && !doc.isStreaming && doc.promptState.tries.count == 2,
              "Stop takes the waiting card away and draws nothing")

        // 4b. A cheap draft runs with no card, and a 10-digit seed (past the server's 32 bits) is folded into range.
        defaults.set(AppModel.promptAskOverDefault, forKey: AppModel.promptAskOverKey)
        seen = await send("a cheap one", answers: [])
        let cheap = doc.promptState.tries.last
        check(seen.cards.isEmpty && doc.promptState.tries.count == 3,
              "a draft under \(CostEstimate.format(AppModel.promptAskOverDefault)) runs without a card (\(seen.cards.map(\.usd)))")
        check(cheap?.seed == 5_512_098_734 & PromptTools.maxSeed && draftTurns().last?.text.contains("draft failed") == false,
              "a seed past 32 bits is folded into the server's range and draws (\(cheap.map { String($0.seed) } ?? "no try"))")

        // 4c. Pinned LoRAs (the header's LoRA menu): every draft on a model they fit uses them, before the agent's own;
        // one for another model is left out and said so; missing trigger words go first; the agent is told.
        let lib = model.store?.library
        let grain = LibraryEntry(id: "smoke-grain", kind: .lora, family: "sdxl", title: "Smoke Grain", link: nil, source: nil,
                                 fileName: "smoke-grain.safetensors", sha256: nil, bytes: nil, baseModel: nil, triggerWords: ["grainy film"])
        let glow = LibraryEntry(id: "smoke-glow", kind: .lora, family: "flux.1", title: "Smoke Glow", link: nil, source: nil,
                                fileName: "smoke-glow.safetensors", sha256: nil, bytes: nil, baseModel: nil, triggerWords: [])
        let extra = LibraryEntry(id: "smoke-extra", kind: .lora, family: "sdxl", title: "Smoke Extra", link: nil, source: nil,
                                 fileName: "smoke-extra.safetensors", sha256: nil, bytes: nil, baseModel: nil, triggerWords: [])
        // A stand-in file on this Mac, uploaded with the job as a library LoRA without a link is (the fake server takes it).
        let loraFile = ModelPaths.directory.appendingPathComponent("loras/smoke-grain.safetensors")
        try? FileManager.default.createDirectory(at: loraFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("smoke".utf8).write(to: loraFile)
        var grainHere = grain
        grainHere.localFile = "loras/smoke-grain.safetensors"
        for e in [grainHere, glow, extra] { lib?.insert(e) }
        defer {
            for e in [grain, glow, extra] { lib?.remove(e.id) }
            try? FileManager.default.removeItem(at: loraFile)
        }
        doc.transcript.promptLoRAs = [PromptLoRAPin(id: "smoke-grain", strength: 0.6), PromptLoRAPin(id: "smoke-glow")]
        let pinHost = ChatPromptHost(chats: model.chatsModel, doc: doc)
        let chosen = PromptTools.draftLoRAs(pinHost, ToolArgs(["loras": [["id": "smoke-extra", "strength": 1.0]]]), model: .sdxl)
        check(chosen.loras.map(\.id) == ["smoke-grain", "smoke-extra"] && chosen.loras.first?.strength == 0.6
              && chosen.pinned == ["Smoke Grain"] && chosen.skipped.first?.contains("Smoke Glow") == true,
              "an SDXL draft takes the pinned SDXL LoRA first, then the agent's, and leaves out the FLUX one (\(chosen))")
        check(PromptTools.withPinnedTriggers("a red fox", pinHost, pinned: chosen.loras) == "grainy film, a red fox"
              && PromptTools.withPinnedTriggers("grainy film, a fox", pinHost, pinned: chosen.loras) == "grainy film, a fox",
              "a pinned LoRA's missing trigger words go first, once")
        let flux = PromptTools.draftLoRAs(pinHost, ToolArgs([:]), model: .flux)
        check(flux.loras.map(\.id) == ["smoke-glow"] && flux.skipped.first?.contains("Smoke Grain") == true,
              "a FLUX draft takes the FLUX one instead")
        defaults.set(AppModel.promptAskOverDefault, forKey: AppModel.promptAskOverKey)
        seen = await send("with the grain", answers: [])
        let grained = doc.promptState.tries.last
        check(grained?.loras.map(\.id) == ["smoke-grain"] && grained?.loras.first?.strength == 0.6
              && grained?.prompt.hasPrefix("grainy film, ") == true,
              "the draft drew with the pinned LoRA and its trigger words (\(grained?.loras.map(\.id) ?? []), \(grained?.prompt.prefix(40) ?? ""); \(draftTurns().last?.text.prefix(200) ?? "no draft"))")
        check(draftTurns().last?.text.contains("The chat's pinned LoRAs: Smoke Grain") == true
              && draftTurns().last?.text.contains("Left out: Smoke Glow") == true,
              "its result names the pinned LoRA used and the one left out")
        check(script.systemPrompt.contains("The user pinned these LoRAs") && script.systemPrompt.contains("Smoke Grain (id smoke-grain, for sdxl), strength 0.6, trigger words: grainy film"),
              "the agent's instructions list the pinned LoRAs")
        defaults.set(0.0, forKey: AppModel.promptAskOverKey)
        doc.transcript.promptLoRAs = nil

        // 4d. A pinned fine-tune (the header's fine-tune menu): every draft on the model it runs on uses it, over the
        // agent's `variant`; a Pony fine-tune runs only on sdxlPony; elsewhere it's left out and said so.
        let tuneFile = ModelPaths.directory.appendingPathComponent("loras/smoke-tune.safetensors")
        try? Data("smoke".utf8).write(to: tuneFile)
        var tune = LibraryEntry(id: "smoke-tune", kind: .model, family: "sdxl", title: "Smoke Tune", link: nil, source: nil,
                                fileName: "smoke-tune.safetensors", sha256: nil, bytes: nil, baseModel: "SDXL 1.0", triggerWords: [])
        tune.localFile = "loras/smoke-tune.safetensors"
        let pony = LibraryEntry(id: "smoke-pony", kind: .model, family: "sdxl", title: "Smoke Pony", link: nil, source: nil,
                                fileName: "smoke-pony.safetensors", sha256: nil, bytes: nil, baseModel: "Pony", triggerWords: [])
        for e in [tune, pony] { lib?.insert(e) }
        defer {
            for e in [tune, pony] { lib?.remove(e.id) }
            try? FileManager.default.removeItem(at: tuneFile)
        }
        check(PromptTools.fineTuneFits(tune, .sdxl) && !PromptTools.fineTuneFits(pony, .sdxl) && PromptTools.fineTuneFits(pony, .sdxlPony)
              && !PromptTools.fineTuneFits(tune, .flux), "an SDXL fine-tune runs on sdxl, a Pony one only on sdxlPony")
        doc.transcript.promptFineTune = "smoke-tune"
        let tuneHost = ChatPromptHost(chats: model.chatsModel, doc: doc)
        let over = PromptTools.draftVariant(tuneHost, ToolArgs(["variant": "smoke-other"]), model: .sdxl)
        let off = PromptTools.draftVariant(tuneHost, ToolArgs(["variant": ""]), model: .flux)
        check(over.variant == "smoke-tune" && over.note.contains("in place of smoke-other") && off.variant.isEmpty
              && off.note.contains("left out"), "the pin wins on SDXL and is left out on FLUX (\(over.note) |\(off.note))")
        defaults.set(AppModel.promptAskOverDefault, forKey: AppModel.promptAskOverKey)
        seen = await send("with the tune", answers: [])
        let tuned = doc.promptState.tries.last
        check(tuned?.variant == "smoke-tune" && draftTurns().last?.text.contains("The chat's pinned fine-tune: Smoke Tune") == true,
              "the draft drew on the pinned fine-tune (\(tuned?.variant ?? "none"); \(draftTurns().last?.text.prefix(160) ?? "no draft"))")
        check(script.systemPrompt.contains("The user pinned a fine-tune: Smoke Tune (id smoke-tune, base SDXL 1.0), on sdxl"),
              "the agent's instructions name the pinned fine-tune")
        defaults.set(0.0, forKey: AppModel.promptAskOverKey)
        doc.transcript.promptFineTune = nil

        // The pinned video speed: the pin wins over the agent's fast/fastest; Fastest is H3's only.
        let sp = PromptTools.videoSpeed(fast: true, fastest: true, pinned: .quality, model: .minimaxVideo)
        let sw = PromptTools.videoSpeed(fast: false, fastest: false, pinned: .fastest, model: .wan)
        let sh = PromptTools.videoSpeed(fast: false, fastest: false, pinned: .fastest, model: .minimaxVideo)
        let sn = PromptTools.videoSpeed(fast: false, fastest: true, pinned: nil, model: .wan)
        check(!sp.fast && !sp.fastest && sw.fast && !sw.fastest && sh.fast && sh.fastest && !sn.fast && sn.fastest,
              "a pinned video speed wins over the agent's fast/fastest, and Fastest is MiniMax H3's only")
        check(PromptTools.speedNote(.fastest, model: .wan).contains("MiniMax H3 only; ran Fast")
              && PromptTools.speedNote(.quality, model: .wan) == " The chat's pinned speed: Quality."
              && PromptTools.speedNote(nil, model: .wan).isEmpty, "a video draft's result names the pinned speed")
        doc.transcript.promptVideoSpeed = "fastest"
        let speedHost = ChatPromptHost(chats: model.chatsModel, doc: doc)
        check(speedHost.pinnedVideoSpeed == .fastest && doc.promptVideoSpeed == .fastest, "the chat's video speed pin reaches its drafts")
        check(PromptEngine.chatPrompt(fixed: nil, character: nil, aspect: nil, state: nil, videoSpeed: "Fastest").contains("pinned the video speed: Fastest"),
              "the agent's instructions name the pinned video speed")
        doc.transcript.promptVideoSpeed = nil

        // 5. The Builder's Refine in Chat: a new prompt chat with the Builder's settings, its prompt in the composer.
        var bd = PromptBuilderDraft()
        bd.model = .flux
        bd.aspect = .square
        bd.characterID = mia.id
        bd.loras = [PromptBuilderLoRA(id: "smoke-grain", strength: 0.7, triggerWords: ["grainy film"])]
        bd.variant = "smoke-tune"
        model.refineInChat(bd, written: WrittenPrompt(prompt: "a red fox, snow", negative: ""))
        if let refined = model.chats.first(where: { $0.id == model.activeChatID }) {
            check(refined.isPrompt && refined.id != doc.id && refined.promptFixedModel == .flux && refined.promptAspect == .square
                  && refined.transcript.promptCharacterID == mia.id, "Refine in Chat opens a prompt chat with the Builder's model, shape and character")
            check(refined.draft.contains("Prompt: a red fox, snow") && refined.transcript.turns.isEmpty,
                  "its prompt waits in the composer, nothing sent")
            check(refined.transcript.promptLoRAs == [PromptLoRAPin(id: "smoke-grain", strength: 0.7)],
                  "the Builder's LoRAs are pinned in the new chat")
            check(refined.transcript.promptFineTune == "smoke-tune", "and its fine-tune")
            model.chatsModel.deleteChat(refined.id)
        } else {
            check(false, "Refine in Chat opens a chat")
        }

        // 5b. The prompt chat drawn by the window's tree: its header's pins and its rows.
        await useTreeChats()
        model.chatsModel.openChat(doc.id)
        try? await Task.sleep(for: .milliseconds(300))
        if let r = try? await chatCommand("chat.inspect", ["id": .string(doc.id.uuidString)]) {
            let items = r["headerItems"].array?.compactMap(\.string) ?? []
            check(r["kind"].string == "prompt" && items.count >= 4,
                  "tree: the prompt chat's header has its pins (\(items.joined(separator: ", ")))")
            check((r["rows"].array ?? []).contains { $0["kind"].string == "step" }, "tree: its drafts are tool steps")
            check(r["bar"].string?.hasSuffix("tries") == true || r["bar"].string?.hasSuffix("try") == true,
                  "tree: its bar counts the tries (\(r["bar"].string ?? ""))")
            // A draft's cost card, drawn above the composer by the tree; Cancel declines it.
            model.chatsModel.sendText(doc, "a red fox in the snow")
            for _ in 0..<300 where doc.costGate == nil && doc.isStreaming { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .milliseconds(300))
            let gated = try? await chatCommand("chat.inspect", ["id": .string(doc.id.uuidString)])
            check(doc.costGate != nil && gated?["gate"].bool == true,
                  "tree: a draft's cost card shows above the composer (gate \(doc.costGate != nil), shown \(gated?["gate"].bool ?? false))")
            doc.costGate = nil
            model.chatsModel.stopReply(doc)
            for _ in 0..<100 where doc.isStreaming { try? await Task.sleep(for: .milliseconds(100)) }
        } else {
            check(false, "tree: chat.inspect reads the prompt chat")
        }
        await useTreeChats(false)

        // 6. Engine Chat… on a Cloud SDXL node: docked beside the graph, its model fixed; Use in Node writes a try in
        // one undo step; the same node reuses the dock; the graph helper takes its place.
        guard let preset = model.preset(id: "cloud-sdxl") else { check(false, "the cloud-sdxl preset"); return false }
        let wf = model.openPreset(preset)
        let target = PromptBuilderTarget(id: "cloud", model: .sdxl, takesNegative: true, loraFamily: "sdxl")
        let dock = model.openPromptDock(target, in: wf)
        check(model.promptDock === dock && dock.isPrompt && dock.promptFixedModel == .sdxl && dock.workflowID == wf.id
              && model.activeChatID == nil && model.helperChats.contains { $0 === dock }, "Engine Chat… docks a prompt chat beside the graph with the node's model")
        check(model.openPromptDock(target, in: wf) === dock, "the same node's dock is reused")
        check(model.canUseEngineTry(in: dock), "Use in Node is offered while its workflow is in front")
        await useTreeChats()
        check(ChatSurfaceStore.shared.helper.front == dock.id.uuidString && ChatSurfaceStore.shared.helper.title == dock.title,
              "tree: the dock is the helper's column, drawn by the window's tree")
        await useTreeChats(false)
        let t1 = state.tries[0]
        model.useEngineTry(EngineTry(n: 1, model: .sdxl, prompt: "a fox, dusk", negative: "blurry", seed: 4242, file: t1.file), in: target)
        let node = wf.graph["cloud"]
        check(node?.inputs["prompt"] == .value(.string("a fox, dusk")) && node?.inputs["negative"] == .value(.string("blurry"))
              && node?.inputs["seed"] == .value(.int(4242)),
              "Use in Node writes the prompt, negative and seed (\(String(describing: node?.inputs["prompt"])), \(String(describing: node?.inputs["seed"])))")
        wf.undoManager.undo()
        check(wf.graph["cloud"]?.inputs["prompt"] != .value(.string("a fox, dusk")), "as one undo step")
        model.showHelper = true
        check(model.promptDock == nil, "showing the graph helper closes the engine chat")
        model.showHelper = false
        model.closeTab(wf.id)

        for t in doc.promptState.tries {
            if let p = model.promptsModel.promptPreviews().first(where: { model.promptsModel.promptPreviewURL($0).path == t.file }) { model.promptsModel.deletePromptPreview(p) }
            else { try? FileManager.default.removeItem(atPath: t.file) }
        }
        model.chatsModel.deleteChat(doc.id)
        say(ok ? "PASS" : "FAILED")
        return ok
    }
}

/// Plays a prompt chat's model: for each user message, a few tool calls, then a line of text.
final class ScriptedPromptChat: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var _system = ""
    /// The last request's system prompt.
    var systemPrompt: String { lock.withLock { _system } }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let msgs = request.messages
        lock.withLock { _system = msgs.first { $0.role == .system }?.text ?? "" }
        let scripts: [(String, [(String, [String: Any])], String)] = [
            ("a red fox in the snow", [
                ("set_checklist", ["items": ["one fox", "snow"]]),
                ("draft", ["model": "sdxl", "prompt": "a red fox standing in deep snow, whole body", "negative": "blurry", "seed": 1]),
                ("verdict", ["attempt": 1, "pass": true]),
            ], "Try 1 passes."),
            ("make it dusk", [
                ("draft", ["model": "sdxl", "prompt": "a red fox standing in deep snow at dusk", "negative": "blurry", "seed": 1]),
            ], "You declined the draft; try 1 is still the best."),
            ("animate try 1", [
                ("draft", ["model": "wan", "prompt": "the fox turns its head toward the camera", "negative": "blurry", "start": 1, "seed": 2]),
            ], "Try 2 animates try 1."),
            ("one more", [
                ("draft", ["model": "sdxl", "prompt": "a red fox in snow", "negative": "", "seed": 3]),
            ], "Stopped."),
            ("with the grain", [
                ("draft", ["model": "sdxl", "prompt": "a red fox in snow, film look", "negative": "", "seed": 7]),
            ], "Try 4 drew with the grain."),
            ("with the tune", [
                ("draft", ["model": "sdxl", "prompt": "a red fox in snow, tuned", "negative": "", "seed": 8, "variant": "smoke-other"]),
            ], "Try 5 drew on the tune."),
            ("a cheap one", [
                ("draft", ["model": "sdxl", "prompt": "a red fox in snow, close up", "negative": "", "seed": 5_512_098_734]),
            ], "Try 3 drew."),
        ]
        let lastUser = msgs.lastIndex { m in m.role == .user && scripts.contains { m.text.contains($0.0) } }
        let script = lastUser.flatMap { i in scripts.first { msgs[i].text.contains($0.0) } }
        let done = lastUser.map { i in msgs[(i + 1)...].filter { $0.role == .tool }.count } ?? 0
        return AsyncThrowingStream { c in
            if let script, done < script.1.count {
                let (name, args) = script.1[done]
                let json = String(data: (try? JSONSerialization.data(withJSONObject: args)) ?? Data(), encoding: .utf8) ?? "{}"
                c.yield(.toolCall(index: 0, id: "p\(msgs.count)", name: name, arguments: json))
            } else {
                c.yield(.content(script?.2 ?? "OK."))
            }
            c.finish()
        }
    }
}
