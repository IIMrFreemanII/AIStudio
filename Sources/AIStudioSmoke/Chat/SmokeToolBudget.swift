import AIStudioAppCore
import Agent
import ChatKit
import Foundation
import LLMClient
import Object3DChats
import AIStudioLibrary
import Objects3D
import PromptStudio
import StudioAgent

/// A client that is never asked: tool lists only need one to exist.
private struct NoClient: ChatStreaming {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

extension SmokeTest {
    /// `--tool-budget` (needs no server): for the coding chat, the Studio agent and a 3D object chat, how many tokens
    /// the tool definitions take in full and with the deferred ones as stubs (plus `tool_search`). Fails when a group
    /// names a tool the agent doesn't have (a renamed tool).
    @MainActor static func runToolBudget(_ model: AppModel) -> Bool {
        var ok = true
        func tokens(_ specs: [ToolSpec]) -> Int { ((try? JSONEncoder().encode(specs))?.count ?? 0) / 4 }
        func report(_ agent: String, tools: [any AgentTool], groups: [ToolGroup]) {
            let have = Set(tools.map(\.name))
            for g in groups {
                let missing = g.tools.filter { !have.contains($0) }
                if !missing.isEmpty {
                    print("[tool-budget] FAIL \(agent): group \(g.name) names tools that don't exist: \(missing.joined(separator: ", "))")
                    ok = false
                }
            }
            let live = groups.map { ToolGroup(name: $0.name, summary: $0.summary, tools: $0.tools.filter(have.contains)) }
                .filter { !$0.tools.isEmpty }
            let names = Set(live.flatMap(\.tools))
            let full = tokens(tools.map(\.spec))
            let deferred = tools.filter { names.contains($0.name) }.map(\.spec)
            let search = ToolSearchTool(deferred: deferred, groups: live)
            let sent = tokens(tools.map { names.contains($0.name) ? ToolDeferral.stub($0.spec) : $0.spec } + [search.spec])
            let saved = full > 0 ? 100 * (full - sent) / full : 0
            print("[tool-budget] \(agent): \(tools.count) tools, full \(full) tokens, sent \(sent) tokens (\(saved)% saved), deferred \(names.count)")
            for g in live { print("[tool-budget]   \(g.name): \(g.tools.joined(separator: ", "))") }
        }

        // Coding chat (a temp folder as its root).
        let skills: [Skill] = []
        let coding = AppModel.codingTools(client: NoClient(), model: "placeholder", codeGraph: false, searchKey: nil, skills: skills,
                                          reasoningEffort: nil, inlineThinking: false) + ChatTools.all
        report("coding", tools: coding, groups: CodingDeferral.groups)

        // Studio agent: its tools and the 3D object tools it proxies.
        let doc = ChatDocument(transcript: ChatTranscript(title: "Studio Agent"))
        let session = StudioSession(app: model, vision: false)
        let workers = StudioWorkers(session: session, client: NoClient(), model: "placeholder", effort: nil, inlineThinking: false, vision: false)
        let objects = StudioObjectTools(app: model, chat: doc)
        let studio = StudioTools.all(session) + StudioTools.architect(workers) + PromptTools.tools(session.prompts, finish: false)
            + objects.tools(session) + ChatTools.all
        report("studio", tools: studio, groups: StudioDeferral.groups(toolNames: studio.map(\.name)))

        // 3D object chat.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tool-budget-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let object = Object3DDocument(project: Object3DProject(name: "Budget"), folder: folder)
        let chat = ChatDocument(transcript: ChatTranscript(title: "Object"))
        let object3D = Object3DTools.tools(objects: model.objects3D, doc: object, chat: chat) + ChatTools.all
        report("object3d", tools: object3D, groups: Object3DDeferral.groups)
        return ok
    }
}
