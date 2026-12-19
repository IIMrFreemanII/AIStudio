import Agent
import AIStudioLibrary
import AppKit
import CharacterCore
import Foundation
import LLMClient
import MovieCore
import PromptStudio
import NodesStandard

/// Prompt chats: the prompt engine as a conversation. Each message is a request; the agent writes, drafts (behind a
/// cost card above the composer), judges and fixes, then asks what to change. The chat keeps every try, so later
/// messages build on them ("animate try 3").
extension ChatsModel {
    /// A new prompt chat in front, on the engine's language model. `idea` is sent as its first message.
    @discardableResult
    package func newPromptChat(idea: String? = nil, characterID: UUID? = nil, fixedModel: PromptModel? = nil,
                       aspect: PromptPreview.Aspect? = nil) -> ChatDocument {
        let doc = newChat(model: host.defaultChatModel)
        doc.transcript.promptChat = true
        doc.transcript.title = "Prompt Chat"
        doc.transcript.promptCharacterID = characterID
        doc.transcript.promptModel = fixedModel?.rawValue
        doc.transcript.promptAspect = aspect?.rawValue
        doc.mode = .acceptEdits
        let idea = idea?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        useEngineModel(doc) { [weak self] in if !idea.isEmpty { self?.sendText(doc, idea) } }
        return doc
    }

    /// Puts the engine's language model on a prompt chat (not the default for other chats). Right after launch the
    /// servers' model lists aren't loaded yet: they're loaded first.
    package func useEngineModel(_ doc: ChatDocument, then: @escaping @MainActor () -> Void = {}) {
        func put(_ k: LLMKey?) {
            guard let k else { return }
            doc.transcript.serverID = k.serverID
            doc.transcript.modelID = k.modelID
        }
        if let k = host.promptsModel.defaultPromptEngineLLM {
            put(k)
            then()
            return
        }
        Task { @MainActor [weak self] in
            // The servers themselves may not be loaded yet either: try for a while.
            for _ in 0..<30 {
                guard let self else { return }
                await self.llm.refreshAll()
                if self.host.promptsModel.defaultPromptEngineLLM != nil { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self else { return }
            put(self.host.promptsModel.defaultPromptEngineLLM ?? (doc.transcript.modelID == nil ? self.host.defaultChatModel : nil))
            then()
        }
    }

    /// The Prompt Builder's prompt in a new prompt chat (Refine in Chat): the Builder's model, character and shape
    /// become the chat's settings, and its prompt waits in the composer for what to change.
    package func refineInChat(_ draft: PromptBuilderDraft, written: WrittenPrompt) {
        let doc = newPromptChat(characterID: draft.characterID, fixedModel: draft.model, aspect: draft.aspect)
        // The Builder's LoRAs are pinned: every draft keeps them.
        if !draft.loras.isEmpty { doc.transcript.promptLoRAs = draft.loras.map { PromptLoRAPin(id: $0.id, strength: $0.strength) } }
        if !draft.variant.isEmpty { doc.transcript.promptFineTune = draft.variant }
        doc.draft = Self.refineMessage(draft, written: written)
        host.studio.mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    package static func refineMessage(_ draft: PromptBuilderDraft, written: WrittenPrompt) -> String {
        var s = "Start from this \(draft.model.title) prompt from the Prompt Builder, draft it and check it:\n\nPrompt: \(written.prompt)"
        if !written.negative.isEmpty { s += "\nNegative: \(written.negative)" }
        return s + "\n\nWhat I want changed: "
    }

    /// The pinned LoRAs for the agent's instructions: title, id, family, strength and trigger words.
    package func pinnedLoRALines(_ pins: [PromptLoRAPin]) -> [String] {
        pins.compactMap { p in
            guard let e = host.promptsModel.loraLibrary?.item(p.id) else { return nil }
            var line = "\(e.title) (id \(e.id)\(e.family.map { ", for \($0)" } ?? "")), strength \(String(format: "%.2g", p.strength))"
            if !e.triggerWords.isEmpty { line += ", trigger words: \(e.triggerWords.prefix(8).joined(separator: ", "))" }
            return line
        }
    }

    /// The pinned fine-tune for the agent's instructions: title, id and the draft models it runs on.
    package func pinnedFineTuneLine(_ id: String?) -> String? {
        guard let id, let e = host.promptsModel.loraLibrary?.item(id) else { return nil }
        let on = PromptTools.fineTuneModels(e).map(\.rawValue).joined(separator: ", ")
        return "\(e.title) (id \(e.id)\(e.baseModel.map { ", base \($0)" } ?? "")), on \(on.isEmpty ? "no draft model" : on)"
    }

    package func promptReply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        let host = ChatPromptHost(chats: self, doc: doc)
        let root = self.host.library.root
        doc.promptRecord = host.record
        let state = doc.promptState
        let fixed = host.fixedModel, aspect = host.aspect
        let character = host.characterID.flatMap { self.host.charactersModel.character($0)?.name }
        let loras = pinnedLoRALines(host.pinnedLoRAs)
        let tune = pinnedFineTuneLine(host.pinnedFineTune)
        let speed = host.pinnedVideoSpeed.map { $0 == .fastest ? "Fastest (MiniMax H3's 4-step AnyFlow 2.0; Wan and LTX run Fast)" : $0.title }
        let skills = loadSkills(root: nil, agent: .prompt)
        var tools = PromptTools.tools(host, finish: false)
        if !skills.isEmpty { tools.append(UseSkillTool(skills: skills)) }
        let memory = memoryStore(for: doc)
        if let memory { tools += MemoryStore.tools(memory) }
        var setup = AgentSetup(tools: tools, root: root) {
            let base = PromptEngine.chatPrompt(fixed: fixed, character: character, aspect: aspect?.rawValue, state: state,
                                               loras: loras, fineTune: tune, videoSpeed: speed)
            let section = SkillStore.promptSection(skills)
            var prompt = section.isEmpty ? base : base + "\n\n" + section
            if let memory { prompt += "\n\n" + MemoryStore.promptSection(memory, scope: memory.scope) }
            return prompt
        }
        setup.readRoots += skills.map(\.folder)
        setup.saveImages = true
        setup.chatOverride = promptChatClient
        setup.toolFinished = { [weak doc] _ in doc?.savePromptRecord(host.record) }
        setup.finished = { [weak doc] in
            guard let doc else { return }
            doc.savePromptRecord(host.record)
            host.record.status = ""
            doc.costGate = nil
        }
        runAgent(doc, key: key, client: client, setup: setup, add: add)
    }
}

extension ChatDocument {
    /// The chat's saved record (empty for a new chat).
    package var promptState: PromptChatState {
        guard let json = transcript.promptState, let data = try? JSONEncoder().encode(json),
              let s = try? JSONDecoder().decode(PromptChatState.self, from: data) else { return PromptChatState() }
        return s
    }

    /// The tries, checklist and verdicts shown: the running reply's record, else the saved one.
    package var promptShown: PromptChatState {
        guard let r = promptRecord else { return promptState }
        return PromptChatState(checklist: r.checklist, tries: r.tries, verdicts: r.verdicts, gpuUSD: r.gpuUSD, llmUSD: r.llmUSD)
    }

    package func savePromptRecord(_ r: PromptEngineRecord) {
        let s = PromptChatState(checklist: r.checklist, tries: r.tries, verdicts: r.verdicts, gpuUSD: r.gpuUSD, llmUSD: r.llmUSD)
        guard let data = try? JSONEncoder().encode(s), let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        if transcript.promptState != json { transcript.promptState = json }
    }

    package var promptFixedModel: PromptModel? { transcript.promptModel.flatMap(PromptModel.init(rawValue:)) }
    package var promptAspect: PromptPreview.Aspect? { transcript.promptAspect.flatMap(PromptPreview.Aspect.init(rawValue:)) }
    package var promptVideoSpeed: ClipSpeed? { transcript.promptVideoSpeed.flatMap(ClipSpeed.init(rawValue:)) }
}

extension ChatsModel {
    /// Prompt chats run a draft without a cost card when it's estimated under this many dollars (0: always ask).
    package nonisolated static let promptAskOverKey = "promptChat.askOverUSD"
    package nonisolated static let promptAskOverDefault = 0.05
    package nonisolated static let promptAskOverChoices: [Double] = [0, 0.02, 0.05, 0.25, 1]
    nonisolated static var promptAskOverUSD: Double {
        (AppDefaults.shared.object(forKey: promptAskOverKey) as? Double) ?? promptAskOverDefault
    }
}

/// A prompt chat's side of the prompt tools: its record (seeded from the saved one, so try numbers go on), its
/// settings, and the cost card above the composer.
@MainActor
package final class ChatPromptHost: PromptToolHost {
    /// The chats (the chat's own settings and saving); `app` is its prompt tools.
    package weak var chats: ChatsModel?
    package var app: PromptsModel? { chats?.host.promptsModel }
    weak var doc: ChatDocument?
    package let record = PromptEngineRecord()
    package let fixedModel: PromptModel?
    package let characterID: UUID?
    package let aspect: PromptPreview.Aspect?
    package let pinnedLoRAs: [PromptLoRAPin]
    package let pinnedFineTune: String?
    package let pinnedVideoSpeed: ClipSpeed?
    package var usesFinish: Bool { false }

    package init(chats: ChatsModel, doc: ChatDocument) {
        self.chats = chats
        self.doc = doc
        fixedModel = doc.promptFixedModel
        characterID = doc.transcript.promptCharacterID.flatMap { chats.host.charactersModel.character($0) != nil ? $0 : nil }
        aspect = doc.promptAspect
        pinnedLoRAs = doc.transcript.promptLoRAs ?? []
        pinnedFineTune = doc.transcript.promptFineTune
        pinnedVideoSpeed = doc.promptVideoSpeed
        let s = doc.promptState
        record.checklist = s.checklist
        record.tries = s.tries
        record.verdicts = s.verdicts
        record.gpuUSD = s.gpuUSD
        record.llmUSD = s.llmUSD
        record.lastDrafted = s.tries.last?.model
    }

    package func approve(_ estimate: CostEstimate) async throws -> Bool {
        guard let doc else { return false }
        if let auto = chats?.promptChatAutoRun { return auto }
        // Cheap drafts (a picture is about a cent) run without a card; the header's "Ask over" menu sets the line.
        if estimate.usd < ChatsModel.promptAskOverUSD { return true }
        final class Pressed { var run = false }
        let pressed = Pressed()
        var estimate = estimate
        if let note = languageModelNote() { estimate.notes.append(note) }
        let gate = CostGate(estimate: estimate, run: { pressed.run = true })
        doc.costGate = gate
        chats?.sessionChanged(doc)
        defer {
            if doc.costGate?.id == gate.id { doc.costGate = nil }
            chats?.sessionChanged(doc)
        }
        while doc.costGate?.id == gate.id { try await Task.sleep(for: .milliseconds(200)) }
        return pressed.run
    }

    /// What the chat's language model has cost on its GPU since it started (cold start and the time it waits while
    /// drafts render included). The chat's own figure counts only its replies, so this is the honest total.
    private func languageModelNote() -> String? {
        guard let key = doc?.modelKey, let st = chats?.llm.status(key), let usd = st.costUSD, usd > 0 else { return nil }
        let gpu = [st.count.map { $0 > 1 ? "\($0)× " : "" } ?? "", st.gpu ?? "its GPU"].joined()
        return "The language model has cost \(CostEstimate.format(usd)) on \(gpu) since it started, and keeps billing while this draft renders."
    }
}
