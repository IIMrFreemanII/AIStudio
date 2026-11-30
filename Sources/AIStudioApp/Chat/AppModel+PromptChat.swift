import Agent
import CharacterCore
import Foundation
import LLMClient
import MovieCore

/// Prompt chats: the prompt engine as a conversation. Each message is a request; the agent writes, drafts (behind a
/// cost card above the composer), judges and fixes, then asks what to change. The chat keeps every try, so later
/// messages build on them ("animate try 3").
extension AppModel {
    /// A new prompt chat in front, on the engine's language model. `idea` is sent as its first message.
    @discardableResult
    func newPromptChat(idea: String? = nil, characterID: UUID? = nil, fixedModel: PromptModel? = nil,
                       aspect: PromptPreview.Aspect? = nil) -> ChatDocument {
        let doc = newChat(model: defaultPromptEngineLLM ?? defaultChatModel)
        doc.transcript.promptChat = true
        doc.transcript.title = "Prompt Chat"
        doc.transcript.promptCharacterID = characterID
        doc.transcript.promptModel = fixedModel?.rawValue
        doc.transcript.promptAspect = aspect?.rawValue
        doc.mode = .acceptEdits
        if let idea = idea?.trimmingCharacters(in: .whitespacesAndNewlines), !idea.isEmpty { sendText(doc, idea) }
        return doc
    }

    func promptReply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        let host = ChatPromptHost(app: self, doc: doc)
        doc.promptRecord = host.record
        let state = doc.promptState
        let fixed = host.fixedModel, aspect = host.aspect
        let character = host.characterID.flatMap { self.character($0)?.name }
        var setup = AgentSetup(tools: PromptTools.tools(host, finish: false), root: library.root) {
            PromptEngine.chatPrompt(fixed: fixed, character: character, aspect: aspect?.rawValue, state: state)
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
        runAgent(doc, key: key, client: client, setup: setup, add: add)
    }
}

extension ChatDocument {
    /// The chat's saved record (empty for a new chat).
    var promptState: PromptChatState {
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

    var promptFixedModel: PromptModel? { transcript.promptModel.flatMap(PromptModel.init(rawValue:)) }
    var promptAspect: PromptPreview.Aspect? { transcript.promptAspect.flatMap(PromptPreview.Aspect.init(rawValue:)) }
}

/// A prompt chat's side of the prompt tools: its record (seeded from the saved one, so try numbers go on), its
/// settings, and the cost card above the composer.
@MainActor
final class ChatPromptHost: PromptToolHost {
    weak var app: AppModel?
    weak var doc: ChatDocument?
    let record = PromptEngineRecord()
    let fixedModel: PromptModel?
    let characterID: UUID?
    let aspect: PromptPreview.Aspect?
    var usesFinish: Bool { false }

    init(app: AppModel, doc: ChatDocument) {
        self.app = app
        self.doc = doc
        fixedModel = doc.promptFixedModel
        characterID = doc.transcript.promptCharacterID.flatMap { app.character($0) != nil ? $0 : nil }
        aspect = doc.promptAspect
        let s = doc.promptState
        record.checklist = s.checklist
        record.tries = s.tries
        record.verdicts = s.verdicts
        record.gpuUSD = s.gpuUSD
        record.llmUSD = s.llmUSD
        record.lastDrafted = s.tries.last?.model
    }

    func approve(_ estimate: CostEstimate) async throws -> Bool {
        guard let doc else { return false }
        if let auto = app?.promptChatAutoRun { return auto }
        final class Pressed { var run = false }
        let pressed = Pressed()
        let gate = CostGate(estimate: estimate, run: { pressed.run = true })
        doc.costGate = gate
        app?.sessionChanged(doc)
        defer {
            if doc.costGate?.id == gate.id { doc.costGate = nil }
            app?.sessionChanged(doc)
        }
        while doc.costGate?.id == gate.id { try await Task.sleep(for: .milliseconds(200)) }
        return pressed.run
    }
}
