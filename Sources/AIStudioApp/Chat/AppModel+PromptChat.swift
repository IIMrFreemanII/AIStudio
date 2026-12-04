import Agent
import AppKit
import CharacterCore
import Foundation
import LLMClient
import MovieCore
import PromptStudio
import ChatKit

/// Prompt chats: the prompt engine as a conversation. Each message is a request; the agent writes, drafts (behind a
/// cost card above the composer), judges and fixes, then asks what to change. The chat keeps every try, so later
/// messages build on them ("animate try 3").
extension AppModel {
    /// A new prompt chat in front, on the engine's language model. `idea` is sent as its first message.
    @discardableResult
    package func newPromptChat(idea: String? = nil, characterID: UUID? = nil, fixedModel: PromptModel? = nil,
                       aspect: PromptPreview.Aspect? = nil) -> ChatDocument {
        let doc = chatsModel.newChat(model: defaultChatModel)
        doc.transcript.promptChat = true
        doc.transcript.title = "Prompt Chat"
        doc.transcript.promptCharacterID = characterID
        doc.transcript.promptModel = fixedModel?.rawValue
        doc.transcript.promptAspect = aspect?.rawValue
        doc.mode = .acceptEdits
        let idea = idea?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        useEngineModel(doc) { [weak self] in if !idea.isEmpty { self?.chatsModel.sendText(doc, idea) } }
        return doc
    }

    /// Puts the engine's language model on a prompt chat (not the default for other chats). Right after launch the
    /// servers' model lists aren't loaded yet: they're loaded first.
    func useEngineModel(_ doc: ChatDocument, then: @escaping @MainActor () -> Void = {}) {
        func put(_ k: LLMKey?) {
            guard let k else { return }
            doc.transcript.serverID = k.serverID
            doc.transcript.modelID = k.modelID
        }
        if let k = promptsModel.defaultPromptEngineLLM {
            put(k)
            then()
            return
        }
        Task { @MainActor [weak self] in
            // The servers themselves may not be loaded yet either: try for a while.
            for _ in 0..<30 {
                guard let self else { return }
                await self.llm.refreshAll()
                if self.promptsModel.defaultPromptEngineLLM != nil { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self else { return }
            put(self.promptsModel.defaultPromptEngineLLM ?? (doc.transcript.modelID == nil ? self.defaultChatModel : nil))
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
        studio.mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func refineMessage(_ draft: PromptBuilderDraft, written: WrittenPrompt) -> String {
        var s = "Start from this \(draft.model.title) prompt from the Prompt Builder, draft it and check it:\n\nPrompt: \(written.prompt)"
        if !written.negative.isEmpty { s += "\nNegative: \(written.negative)" }
        return s + "\n\nWhat I want changed: "
    }

    /// A prompt chat docked beside `wf` for one node: the node's model is fixed, and Use in Node writes a try into
    /// it. The same node's open dock is reused; another node's is saved and replaced.
    @discardableResult
    package func openPromptDock(_ target: PromptBuilderTarget, in wf: WorkflowDocument) -> ChatDocument {
        if let d = promptDock, d.workflowID == wf.id, d.promptTarget == target {
            activeChatID = nil
            return d
        }
        closePromptDock()
        let k = promptsModel.defaultPromptEngineLLM ?? defaultChatModel
        var t = ChatTranscript(serverID: k?.serverID, modelID: k?.modelID)
        t.promptChat = true
        t.promptModel = target.model.rawValue
        t.permissionMode = PermissionMode.acceptEdits.rawValue
        let node = wf.graph[target.id]
        t.title = "Prompt: " + (node.flatMap { registry.schema($0.type)?.displayName } ?? target.model.title)
        let doc = ChatDocument(transcript: t)
        useEngineModel(doc)
        doc.workflowID = wf.id
        doc.promptTarget = target
        helperChats.append(doc)
        promptDock = doc
        showHelper = false
        activeChatID = nil
        return doc
    }

    func closePromptDock() {
        guard let d = promptDock else { return }
        if !d.transcript.turns.isEmpty { chatsModel.saveChat(d) }
        if !d.isStreaming { helperChats.removeAll { $0 === d } }
        promptDock = nil
    }

    /// Whether a try can go into the docked chat's node now: its workflow is in front and still has the node.
    package func canUseEngineTry(in doc: ChatDocument) -> Bool {
        guard let target = doc.promptTarget, let wf = doc.workflowID, activeTabID == wf, workflowInFront else { return false }
        return active.graph[target.id] != nil
    }

    /// A try into a node, as one undo step: prompt, negative, seed, fine-tune and LoRAs.
    package func useEngineTry(_ t: EngineTry, in target: PromptBuilderTarget) {
        // A node left at its defaults has no value for these yet: ask its schema whether it takes them.
        let schema = active.graph[target.id].flatMap { registry.schema($0.type) }
        mutate("Prompt Engine", undoManager: activeUndoManager) { g in
            try? g.setValue(.string(t.prompt), node: target.id, input: "prompt")
            if target.takesNegative { try? g.setValue(.string(t.negative), node: target.id, input: "negative") }
            if schema?.input("seed") != nil { try? g.setValue(.int(t.seed), node: target.id, input: "seed") }
            if !t.variant.isEmpty, schema?.input("model") != nil {
                try? g.setValue(.string(t.variant), node: target.id, input: "model")
            }
            if target.loraFamily != nil {
                let loras = t.loras.map { PromptBuilderLoRA(id: $0.id, strength: $0.strength, triggerWords: $0.triggerWords) }
                PromptBuilderDraft.wireLoRAs(loras, into: target.id, graph: &g)
            }
        }
    }

    /// The pinned LoRAs for the agent's instructions: title, id, family, strength and trigger words.
    func pinnedLoRALines(_ pins: [PromptLoRAPin]) -> [String] {
        pins.compactMap { p in
            guard let e = store?.library.item(p.id) else { return nil }
            var line = "\(e.title) (id \(e.id)\(e.family.map { ", for \($0)" } ?? "")), strength \(String(format: "%.2g", p.strength))"
            if !e.triggerWords.isEmpty { line += ", trigger words: \(e.triggerWords.prefix(8).joined(separator: ", "))" }
            return line
        }
    }

    /// The pinned fine-tune for the agent's instructions: title, id and the draft models it runs on.
    func pinnedFineTuneLine(_ id: String?) -> String? {
        guard let id, let e = store?.library.item(id) else { return nil }
        let on = PromptTools.fineTuneModels(e).map(\.rawValue).joined(separator: ", ")
        return "\(e.title) (id \(e.id)\(e.baseModel.map { ", base \($0)" } ?? "")), on \(on.isEmpty ? "no draft model" : on)"
    }

    func promptReply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        let host = ChatPromptHost(app: self, doc: doc)
        doc.promptRecord = host.record
        let state = doc.promptState
        let fixed = host.fixedModel, aspect = host.aspect
        let character = host.characterID.flatMap { self.charactersModel.character($0)?.name }
        let loras = pinnedLoRALines(host.pinnedLoRAs)
        let tune = pinnedFineTuneLine(host.pinnedFineTune)
        var setup = AgentSetup(tools: PromptTools.tools(host, finish: false), root: library.root) {
            PromptEngine.chatPrompt(fixed: fixed, character: character, aspect: aspect?.rawValue, state: state, loras: loras,
                                    fineTune: tune)
        }
        setup.saveImages = true
        setup.chatOverride = promptChatClient
        setup.toolFinished = { [weak doc] _ in doc?.savePromptRecord(host.record) }
        setup.finished = { [weak doc] in
            guard let doc else { return }
            doc.savePromptRecord(host.record)
            host.record.status = ""
            doc.costGate = nil
        }
        chatsModel.runAgent(doc, key: key, client: client, setup: setup, add: add)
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
    var promptShown: PromptChatState {
        guard let r = promptRecord else { return promptState }
        return PromptChatState(checklist: r.checklist, tries: r.tries, verdicts: r.verdicts, gpuUSD: r.gpuUSD, llmUSD: r.llmUSD)
    }

    func savePromptRecord(_ r: PromptEngineRecord) {
        let s = PromptChatState(checklist: r.checklist, tries: r.tries, verdicts: r.verdicts, gpuUSD: r.gpuUSD, llmUSD: r.llmUSD)
        guard let data = try? JSONEncoder().encode(s), let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        if transcript.promptState != json { transcript.promptState = json }
    }

    package var promptFixedModel: PromptModel? { transcript.promptModel.flatMap(PromptModel.init(rawValue:)) }
    package var promptAspect: PromptPreview.Aspect? { transcript.promptAspect.flatMap(PromptPreview.Aspect.init(rawValue:)) }
}

extension AppModel {
    /// Prompt chats run a draft without a cost card when it's estimated under this many dollars (0: always ask).
    package nonisolated static let promptAskOverKey = "promptChat.askOverUSD"
    package nonisolated static let promptAskOverDefault = 0.05
    nonisolated static let promptAskOverChoices: [Double] = [0, 0.02, 0.05, 0.25, 1]
    nonisolated static var promptAskOverUSD: Double {
        (UserDefaults.standard.object(forKey: promptAskOverKey) as? Double) ?? promptAskOverDefault
    }
}

/// A prompt chat's side of the prompt tools: its record (seeded from the saved one, so try numbers go on), its
/// settings, and the cost card above the composer.
@MainActor
package final class ChatPromptHost: PromptToolHost {
    /// The app (the chat's own settings and saving); `app` is its prompt tools.
    package weak var appModel: AppModel?
    package var app: PromptsModel? { appModel?.promptsModel }
    weak var doc: ChatDocument?
    package let record = PromptEngineRecord()
    package let fixedModel: PromptModel?
    package let characterID: UUID?
    package let aspect: PromptPreview.Aspect?
    package let pinnedLoRAs: [PromptLoRAPin]
    package let pinnedFineTune: String?
    package var usesFinish: Bool { false }

    package init(app: AppModel, doc: ChatDocument) {
        appModel = app
        self.doc = doc
        fixedModel = doc.promptFixedModel
        characterID = doc.transcript.promptCharacterID.flatMap { app.charactersModel.character($0) != nil ? $0 : nil }
        aspect = doc.promptAspect
        pinnedLoRAs = doc.transcript.promptLoRAs ?? []
        pinnedFineTune = doc.transcript.promptFineTune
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
        if let auto = appModel?.promptChatAutoRun { return auto }
        // Cheap drafts (a picture is about a cent) run without a card; the header's "Ask over" menu sets the line.
        if estimate.usd < AppModel.promptAskOverUSD { return true }
        final class Pressed { var run = false }
        let pressed = Pressed()
        var estimate = estimate
        if let note = languageModelNote() { estimate.notes.append(note) }
        let gate = CostGate(estimate: estimate, run: { pressed.run = true })
        doc.costGate = gate
        appModel?.chatsModel.sessionChanged(doc)
        defer {
            if doc.costGate?.id == gate.id { doc.costGate = nil }
            appModel?.chatsModel.sessionChanged(doc)
        }
        while doc.costGate?.id == gate.id { try await Task.sleep(for: .milliseconds(200)) }
        return pressed.run
    }

    /// What the chat's language model has cost on its GPU since it started (cold start and the time it waits while
    /// drafts render included). The chat's own figure counts only its replies, so this is the honest total.
    private func languageModelNote() -> String? {
        guard let key = doc?.modelKey, let st = appModel?.llm.status(key), let usd = st.costUSD, usd > 0 else { return nil }
        let gpu = [st.count.map { $0 > 1 ? "\($0)× " : "" } ?? "", st.gpu ?? "its GPU"].joined()
        return "The language model has cost \(CostEstimate.format(usd)) on \(gpu) since it started, and keeps billing while this draft renders."
    }
}
