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
        let skills = chatsModel.loadSkills(root: root, agent: .coding)
        let inline = llm.model(key)?.reasoningParser == nil
        let codeGraph = chatsModel.codeGraphEnabled
        let memory = chatsModel.memoryStore(for: doc)
        let definitions = SubagentTypes.load(root: root)
        // Installed models a subagent type may name, found by id or display name (Claude only in a Claude chat).
        var known: [String: (client: any ChatStreaming, model: String)] = [:]
        var clients: [String: any ChatStreaming] = [:]
        for (server, m) in llm.models where !ClaudeSource.isClaude(server.id) || ClaudeSource.isClaude(key) {
            guard let c = clients[server.id] ?? llm.client(server.id)?.chat else { continue }
            clients[server.id] = c
            for k in [m.id.lowercased(), m.name.lowercased()] where known[k] == nil { known[k] = (c, m.id) }
        }
        let models = known
        let limit = chatsModel.contextLimit(for: key)
        var tools = Self.codingTools(client: client.chat, model: ClaudeSource.helperModel(for: key), codeGraph: codeGraph,
                                     searchKey: chatsModel.searchAPIKey, skills: skills,
                                     reasoningEffort: doc.transcript.reasoningEffort, inlineThinking: inline,
                                     definitions: definitions,
                                     resolveModel: { models[$0.trimmingCharacters(in: .whitespaces).lowercased()] },
                                     editRunner: { def, prompt, effort, client, model, ctx in
            let run = "task-" + UUID().uuidString.prefix(8).lowercased()
            let runner = AgentFlowRunner(client: client, model: model, root: ctx.root, flowName: "task", runID: run,
                                         codeGraph: codeGraph, reasoningEffort: effort, inlineThinking: inline, contextLimit: limit)
            let parent = ctx.callID
            let onOutput = ctx.onOutput
            let steps = StepLog()
            let spec = FlowAgentSpec(id: run, label: def.name, prompt: def.prompt + "\n\n" + prompt, mode: .edit, effort: effort)
            let result = try await runner.run(spec) { e in
                if case .step(let title) = e {
                    steps.add("• \(title)")
                    onOutput?(parent, "• \(title)\n")
                }
            }
            let tail = result.branch.map { "\n\nBranch: \($0)" } ?? "\n\nIt changed nothing."
            let done = steps.values
            return ToolOutput(result.text + tail, detail: done.isEmpty ? nil : done.joined(separator: "\n"))
        })
        if let memory { tools += MemoryStore.tools(memory) }
        let coAuthor = chatsModel.gitCoAuthorLine(for: doc)
        var setup = AgentSetup(tools: tools, root: root) {
            let map = codeGraph ? await ProjectGraphs.shared.hubs(root: root) : nil
            let base = await ProjectContext.systemPrompt(root: root, mode: doc.mode, coAuthor: coAuthor, projectMap: map,
                                                            flows: FlowStore.promptSection(FlowStore.list(root: root)), uiTools: true)
            let section = SkillStore.promptSection(skills)
            var prompt = section.isEmpty ? base : base + "\n\n" + section
            prompt += "\n\n" + SubagentTypes.promptSection(definitions)
            if let memory { prompt += "\n\n" + MemoryStore.promptSection(memory, scope: memory.scope) }
            return prompt
        }
        setup.readRoots = skills.map(\.folder)
        setup.coding = true
        setup.uiTools = true
        setup.deferred = CodingDeferral.groups
        chatsModel.runAgent(doc, key: key, client: client, setup: setup, add: add)
    }

    /// A coding chat's tools. Only the specs matter for the client and model (the task tool's subagents use them).
    package static func codingTools(client: any ChatStreaming, model: String, codeGraph: Bool, searchKey: String?, skills: [Skill],
                                    reasoningEffort: String?, inlineThinking: Bool,
                                    definitions: [AgentDefinition] = SubagentTypes.builtIns,
                                    resolveModel: TaskTool.ModelResolver? = nil,
                                    editRunner: TaskTool.EditRunner? = nil) -> [any AgentTool] {
        let graphTools: [any AgentTool] = codeGraph ? [CodeGraphTool()] : []
        let task = TaskTool(client: client, model: model, tools: TaskTool.defaultTools + graphTools + [WebFetchTool()],
                            reasoningEffort: reasoningEffort, inlineThinking: inlineThinking,
                            definitions: definitions, resolveModel: resolveModel, editRunner: editRunner)
        var tools: [any AgentTool] = CodingTools.all + graphTools + [WebFetchTool(), OpenPageTool(), ExitPlanTool(), task, FlowTool()]
            + SessionTools.all + [ReadTerminalTool()] + UITools.all
        tools.append(WebSearchTool(apiKey: searchKey))  // DuckDuckGo without a key
        if !skills.isEmpty { tools.append(UseSkillTool(skills: skills)) }
        return tools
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

/// The step titles an edit subagent has sent so far (written from the runner's event callback).
private final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ s: String) { lock.withLock { list.append(s) } }
    var values: [String] { lock.withLock { list } }
}

/// The coding chat's rarely used tools, sent as stubs and loaded with `tool_search`.
package enum CodingDeferral {
    package static let groups = [
        ToolGroup(name: "ui", summary: "drive other Mac apps (look, click, type, record)",
                  tools: ["ui_apps", "ui_elements", "ui_click", "ui_type", "ui_key", "ui_scroll", "ui_drag", "ui_screenshot", "ui_record"]),
        ToolGroup(name: "sessions", summary: "start and talk to other sessions",
                  tools: ["start_session", "propose_session", "send_to_session", "list_sessions", "hand_off"]),
        ToolGroup(name: "web", summary: "search the web and read pages", tools: ["web_search", "web_fetch", "open_page"]),
        ToolGroup(name: "more", summary: "other tools", tools: ["read_terminal", "show_widget", "flow"]),
    ]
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
    package func featureHeaderEntries(_ doc: ChatDocument) -> [ChatHeaderEntry] { chatsModel.characterHeaderEntries(doc) }
    package func featureBarEntries(_ doc: ChatDocument) -> [ChatBarEntry] { chatsModel.characterBarEntries(doc) }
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
