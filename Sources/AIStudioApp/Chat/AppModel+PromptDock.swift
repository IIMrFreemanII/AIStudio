import Agent
import CharacterCore
import MovieCore
import ChatKit
import Foundation
import LLMClient
import PromptStudio

/// A prompt chat docked beside a workflow for one node (the chat itself lives in ChatKit; the node is the app's).
extension AppModel {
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

    package func closePromptDock() {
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

}

/// Prompt chats live in ChatKit; the app's menus, Welcome page, Builder and smokes start them through these.
extension AppModel {
    @discardableResult
    package func newPromptChat(idea: String? = nil, characterID: UUID? = nil, fixedModel: PromptModel? = nil,
                               aspect: PromptPreview.Aspect? = nil) -> ChatDocument {
        chatsModel.newPromptChat(idea: idea, characterID: characterID, fixedModel: fixedModel, aspect: aspect)
    }
    package func refineInChat(_ draft: PromptBuilderDraft, written: WrittenPrompt) { chatsModel.refineInChat(draft, written: written) }
    func useEngineModel(_ doc: ChatDocument, then: @escaping @MainActor () -> Void = {}) { chatsModel.useEngineModel(doc, then: then) }
    package var promptChatClient: (any ChatStreaming)? {
        get { chatsModel.promptChatClient }
        set { chatsModel.promptChatClient = newValue }
    }
    var promptChatAutoRun: Bool? {
        get { chatsModel.promptChatAutoRun }
        set { chatsModel.promptChatAutoRun = newValue }
    }
    package nonisolated static var promptAskOverKey: String { ChatsModel.promptAskOverKey }
    package nonisolated static var promptAskOverDefault: Double { ChatsModel.promptAskOverDefault }
    nonisolated static var promptAskOverChoices: [Double] { ChatsModel.promptAskOverChoices }
}
