import Agent
import AIStudioLibrary
import Foundation
import LLMClient
import Objects3D
import ChatKit

/// A 3D object's agent chat: kept with the other chats in the chat store, but shown only in the object's workspace.
extension ChatsModel {
    /// The object's agent chat: loaded from the chat store (project.chatID) or made new on the prompt engine's
    /// language model (vision), titled "<name> · Agent", mode acceptEdits. Kept in `helperChats` while the object is open.
    @discardableResult
    package func objectChat(_ doc: Object3DDocument, objects: Objects3DModel) -> ChatDocument {
        if let c = doc.chat { return c }
        if let c = host.helperChats.first(where: { $0.transcript.object3D == doc.id }) {
            doc.chat = c
            return c
        }
        let chat: ChatDocument
        if let id = doc.project.chatID, var t = chatStore.load(id) {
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
                objects.saveObject3D(doc)
            }
        }
        host.helperChats.append(chat)
        doc.chat = chat
        return chat
    }

    /// Saves the chat (when it has turns) and lets it go (kept while a reply is still running, like closePromptDock).
    package func closeObjectChat(_ doc: Object3DDocument) {
        guard let chat = doc.chat else { return }
        if !chat.transcript.turns.isEmpty { saveChat(chat) }
        if !chat.isStreaming { host.helperChats.removeAll { $0 === chat } }
        doc.chat = nil
    }

    /// The agent's reply in an object's chat: Object3DTools with the object's folder as root, pictures kept on the cards.
    package func object3DReply(_ chat: ChatDocument, objects: Objects3DModel, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        guard let doc = objects.objects.first(where: { $0.id == chat.transcript.object3D }) else {
            var t = ChatTurn(role: .assistant, text: "")
            t.error = "Open the 3D object to talk to its agent."
            add(t)
            return
        }
        let skills = loadSkills(root: nil, agent: .object)
        var tools = Object3DTools.tools(objects: objects, doc: doc, chat: chat)
        if !skills.isEmpty { tools.append(UseSkillTool(skills: skills)) }
        let memory = memoryStore(for: chat)
        if let memory { tools += MemoryStore.tools(memory) }
        var setup = AgentSetup(tools: tools, root: objects.objectStore.folder(doc.id)) {
            let base = Object3DTools.systemPrompt(doc)
            let section = SkillStore.promptSection(skills)
            var prompt = section.isEmpty ? base : base + "\n\n" + section
            if let memory { prompt += "\n\n" + MemoryStore.promptSection(memory, scope: memory.scope) }
            return prompt
        }
        setup.readRoots += skills.map(\.folder)
        setup.saveImages = true
        setup.deferred = Object3DDeferral.groups
        setup.chatOverride = object3DChatClient
        setup.finished = { [weak self, weak chat, weak doc, weak objects] in
            if let chat { self?.saveChat(chat) }
            if let doc { objects?.saveObject3D(doc) }
        }
        runAgent(chat, key: key, client: client, setup: setup, add: add)
    }
}

/// The object chat's rarely used tools, sent as stubs and loaded with `tool_search`.
package enum Object3DDeferral {
    package static let groups = [
        ToolGroup(name: "views", summary: "multi-view input", tools: ["make_views", "use_as_view", "remove_view", "set_multi_view"]),
        ToolGroup(name: "topology", summary: "quad remesh and loops", tools: ["remesh", "find_loops", "clear_detail", "clear_loops"]),
        ToolGroup(name: "render", summary: "views, cameras and renders", tools: ["set_view", "set_camera", "render_still", "render_turntable"]),
        ToolGroup(name: "pins", summary: "pins and versions", tools: ["look_at_pin", "resolve_pin", "show_version"]),
    ]
}

extension Object3DDocument {
    /// The object's agent chat, typed (the feature library keeps it as an opaque handle).
    package var chat: ChatDocument? {
        get { agentChat as? ChatDocument }
        set { agentChat = newValue }
    }
}
