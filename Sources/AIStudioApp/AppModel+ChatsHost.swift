import Agent
import AIStudioLibrary
import ClaudeEngine
import CharacterChats
import ChatKit
import Object3DChats
import CodeEditing
import Foundation
import GraphRuntime
import LLMClient
import SwiftUI
import NodesRemote

/// The app is the chats' host: their library folders and connections, what is in front, and the reply of each kind
/// of chat a feature answers.
extension AppModel: ChatsHost {
    /// Registers the replies of the chats the features answer (all but plain chats, which ChatKit answers itself).
    func registerChatReplies() {
        chatsModel.replyHandlers = [
            .character: { [unowned self] doc, key, client, add, sibling in
                // A retry is the same character's reply again; a new message goes to whoever answers it.
                let again = sibling.flatMap { doc.transcript.turn($0)?.speaker }.map { [$0] }
                chatsModel.characterReply(doc, key: key, client: client, add: add, speakers: again)
            },
            .coding: { [unowned self] doc, key, client, add, _ in codingReply(doc, key: key, client: client, add: add) },
            .studio: { [unowned self] doc, key, client, add, _ in studio.reply(doc, key: key, client: client, add: add) },
            .object3D: { [unowned self] doc, key, client, add, _ in
                chatsModel.object3DReply(doc, objects: objects3D, key: key, client: client, add: add)
            },
            .prompt: { [unowned self] doc, key, client, add, _ in chatsModel.promptReply(doc, key: key, client: client, add: add) },
            .graphHelper: { [unowned self] doc, key, client, add, _ in graphHelperReply(doc, key: key, client: client, add: add) },
        ]
    }

    package func openChatElsewhere(_ id: UUID) -> Bool {
        // The Studio agent's sessions open in its floating panel.
        if studio.chat?.id == id || chatSummaries.first(where: { $0.id == id })?.studio == true {
            studio.open(chatID: id)
            return true
        }
        if chats.contains(where: { $0.id == id }) { return false }
        // A 3D object's agent chat opens with its object.
        if let object = objects.first(where: { $0.chat?.id == id })?.id
            ?? (chatSummaries.first(where: { $0.id == id })?.object3D == true ? chatsModel.chatStore.load(id)?.object3D : nil) {
            objects3D.openObject3D(object)
            return true
        }
        // The docked prompt chat shows beside its workflow.
        if let dock = promptDock, dock.id == id, let wf = dock.workflowID {
            activate(wf)
            activeChatID = nil
            return true
        }
        // A tab's graph helper opens docked on that tab.
        if let wf = tabs.first(where: { $0.helperChatID == id }) {
            activate(wf.id)
            activeChatID = nil
            showHelper = true
            return true
        }
        return false
    }

    package var dockedHelper: ChatDocument? { showHelper ? existingHelper(active) : nil }

    /// The thinking effort a coding chat gets while it's left at Default: Medium, or On for on/off models.
    static func codingEffortDefault(_ efforts: [String]) -> String? {
        efforts.contains("medium") ? "medium" : efforts.contains("on") ? "on" : nil
    }

    /// A coding chat: the coding tools, skills, the project map, sessions, flows and the UI tools, in its project.
    private func codingReply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        guard let root = doc.projectURL else { return }
        // Thinking left at Default: coding goes better with some (a test run at the server's default barely thought).
        if doc.transcript.reasoningEffort == nil, let e = Self.codingEffortDefault(llm.model(key)?.efforts ?? []) {
            doc.reasoningEffort = e
        }
        let skills = chatsModel.loadSkills(root: root)
        let inline = llm.model(key)?.reasoningParser == nil
        let codeGraph = chatsModel.codeGraphEnabled
        let graphTools: [any AgentTool] = codeGraph ? [CodeGraphTool()] : []
        let task = TaskTool(client: client.chat, model: ClaudeSource.helperModel(for: key), tools: TaskTool.defaultTools + graphTools + [WebFetchTool()],
                            reasoningEffort: doc.transcript.reasoningEffort, inlineThinking: inline)
        var tools: [any AgentTool] = CodingTools.all + graphTools + [WebFetchTool(), OpenPageTool(), ExitPlanTool(), task, FlowTool()]
            + SessionTools.all + [ReadTerminalTool()] + UITools.all
        tools.append(WebSearchTool(apiKey: chatsModel.searchAPIKey))  // DuckDuckGo without a key
        if !skills.isEmpty { tools.append(UseSkillTool(skills: skills)) }
        let coAuthor = chatsModel.gitCoAuthorLine(for: doc)
        var setup = AgentSetup(tools: tools, root: root) {
            let map = codeGraph ? await ProjectGraphs.shared.hubs(root: root) : nil
            let base = await ProjectContext.systemPrompt(root: root, mode: doc.mode, coAuthor: coAuthor, projectMap: map,
                                                            flows: FlowStore.promptSection(FlowStore.list(root: root)), uiTools: true)
            let section = SkillStore.promptSection(skills)
            return section.isEmpty ? base : base + "\n\n" + section
        }
        setup.readRoots = skills.map(\.folder)
        setup.coding = true
        setup.uiTools = true
        chatsModel.runAgent(doc, key: key, client: client, setup: setup, add: add)
    }

    /// A workflow tab's graph helper: the graph tools on its workflow.
    private func graphHelperReply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        guard let workflow = document(id: doc.workflowID) ?? (doc.workflowID == nil ? active : nil) else {
            var t = ChatTurn(role: .assistant, text: "")
            t.error = "Its workflow tab was closed."
            add(t)
            return
        }
        let session = GraphHelperSession(app: self, workflow: workflow)
        let mode = doc.mode
        var setup = AgentSetup(tools: GraphHelper.tools(session), root: library.root) {
            GraphHelper.systemPrompt(session, mode: mode)
        }
        setup.finished = { [weak doc] in
            if let edit = session.commit() { doc?.lastHelperEdit = edit }
        }
        chatsModel.runAgent(doc, key: key, client: client, setup: setup, add: add)
    }
}

extension AppModel {
    package func chatLeftFront(_ id: UUID) { leaveFront(.chat(id)) }
}

extension AppModel {
    package func featureHeaderItems(_ doc: ChatDocument) -> AnyView {
        AnyView(Group {
            if doc.isCharacter { CharacterHeaderItems(doc: doc) }
        })
    }
    package func featureComposerBar(_ doc: ChatDocument) -> AnyView {
        AnyView(Group {
            if doc.isCharacter { CharacterMediaBar(doc: doc) }
        })
    }
    package func chatShown(_ doc: ChatDocument) { chatsModel.characterChatShown(doc) }
    package func motionCharacter(_ doc: ChatDocument) -> Companion? { chatsModel.motionCharacter(doc) }
    package func requestMotion(_ doc: ChatDocument, clip: String, character c: Companion) {
        chatsModel.requestMotion(doc, clip: clip, character: c)
    }
}

extension AppModel {
    package func helperWorkflowInfo(_ chat: ChatDocument) -> (graph: Graph, name: String)? {
        helperWorkflow(chat).map { ($0.graph, $0.name) }
    }
    package func makeObject3D(fromPicture url: URL, title: String?) { _ = objects3D.makeObject3D(fromPicture: url, title: title) }
    package func openModelAsObject3D(_ url: URL, title: String?) { _ = objects3D.openModelAsObject3D(url, title: title) }
}
