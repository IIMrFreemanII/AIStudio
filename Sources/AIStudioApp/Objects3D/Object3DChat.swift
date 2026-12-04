import Agent
import AIStudioLibrary
import Foundation
import LLMClient
import Objects3D
import ChatKit

/// A 3D object's agent chat: kept with the other chats in the chat store, but shown only in the object's workspace.
extension AppModel {
    /// The object's agent chat: loaded from the chat store (project.chatID) or made new on the prompt engine's
    /// language model (vision), titled "<name> · Agent", mode acceptEdits. Kept in `helperChats` while the object is open.
    @discardableResult
    func objectChat(_ doc: Object3DDocument) -> ChatDocument {
        if let c = doc.chat { return c }
        if let c = helperChats.first(where: { $0.transcript.object3D == doc.id }) {
            doc.chat = c
            return c
        }
        let chat: ChatDocument
        if let id = doc.project.chatID, var t = chatsModel.chatStore.load(id) {
            t.stopRunningTools()
            t.object3D = doc.id
            chat = ChatDocument(transcript: t)
            if chat.modelKey == nil { useEngineModel(chat) }
        } else {
            var t = ChatTranscript(id: doc.project.chatID ?? UUID())
            t.title = "\(doc.project.name) · Agent"
            t.object3D = doc.id
            t.permissionMode = PermissionMode.acceptEdits.rawValue
            chat = ChatDocument(transcript: t)
            chat.mode = .acceptEdits
            useEngineModel(chat)
            if doc.project.chatID != chat.id {
                doc.project.chatID = chat.id
                objects3D.saveObject3D(doc)
            }
        }
        helperChats.append(chat)
        doc.chat = chat
        return chat
    }

    /// Saves the chat (when it has turns) and lets it go (kept while a reply is still running, like closePromptDock).
    func closeObjectChat(_ doc: Object3DDocument) {
        guard let chat = doc.chat else { return }
        if !chat.transcript.turns.isEmpty { chatsModel.saveChat(chat) }
        if !chat.isStreaming { helperChats.removeAll { $0 === chat } }
        doc.chat = nil
    }

    /// The agent's reply in an object's chat: Object3DTools with the object's folder as root, pictures kept on the cards.
    func object3DReply(_ chat: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        guard let doc = objects.first(where: { $0.id == chat.transcript.object3D }) else {
            var t = ChatTurn(role: .assistant, text: "")
            t.error = "Open the 3D object to talk to its agent."
            add(t)
            return
        }
        var setup = AgentSetup(tools: Object3DTools.tools(app: self, doc: doc, chat: chat), root: objectStore.folder(doc.id)) {
            Object3DTools.systemPrompt(doc)
        }
        setup.saveImages = true
        setup.chatOverride = object3DChatClient
        setup.finished = { [weak self, weak chat, weak doc] in
            if let chat { self?.chatsModel.saveChat(chat) }
            if let doc { self?.objects3D.saveObject3D(doc) }
        }
        chatsModel.runAgent(chat, key: key, client: client, setup: setup, add: add)
    }
}
