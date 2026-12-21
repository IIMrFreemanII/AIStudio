import AIStudioGraph
import AppGraph
import Foundation
import GraphRuntime
import MetalGraphicsAutomation

/// AIStudio's app graph (MetalGraphics' docs/AppGraph.md): the open workflows with their nodes and wires, the
/// history's results, the chats, and the studios' documents (characters, movies, 3D objects), as nodes and links an
/// agent queries instead of dumping the model. The agent link's host (`AIStudioAgentLink`) reads it, so the Agent
/// app's `graph_*` tools answer for AIStudio, and the `appgraph.*` commands do over automation (`graph.*` are the
/// canvas's). Pull-only: the providers read the models when something asks, and nothing runs per frame. The nodes and
/// links are made in `AIStudioGraphContent` (Foundation only, tested in `AIStudioGraphTests`); here the models become
/// its snapshots.
@MainActor
package enum AIStudioGraph {
    /// The model the providers read: nil before the app's model exists (they then add nothing).
    package static var model: @MainActor () -> AppModel? = { try? AIStudioAutomation.ready() }

    /// AIStudio's providers, new ones each call: a graph session keeps its own.
    package static func providers() -> [any AppGraphProvider] {
        [WorkflowsProvider(), ChatsProvider(), StudiosProvider()]
    }

    /// The graph the `appgraph.*` commands read: AIStudio's providers and the windows' labelled controls.
    package static let session = AppGraphSession(providers: providers() + [WindowsGraphProvider()])

    /// `appgraph.query`, `appgraph.explain`, `appgraph.path`, `appgraph.report`, `appgraph.inspect`: the library's
    /// `graph.*` app-graph commands under a name of their own, as `graph.*` are the node graph's.
    package static var commands: [String: AutomationHost.Command] {
        AppGraphCommands.commands({ session }).reduce(into: [:]) { $0["app" + $1.key] = $1.value }
    }

    // MARK: - Snapshots

    package static func workflows(_ m: AppModel) -> [AIStudioGraphContent.Workflow] {
        m.tabs.map { tab in
            let nodes = tab.graph.nodes.map { n in
                AIStudioGraphContent.Workflow.Node(id: n.id, type: n.type, title: n.title, status: status(tab.nodeStates[n.id]),
                                                   collapsed: n.isCollapsed)
            }
            var links: [AIStudioGraphContent.Workflow.Link] = []
            for n in tab.graph.nodes {
                for (input, value) in n.inputs.sorted(by: { $0.key < $1.key }) {
                    if case .link(let from, let output) = value { links.append(.init(from: from, output: output, to: n.id, input: input)) }
                }
            }
            let outputs = tab.outputs.map { AIStudioGraphContent.Workflow.Output(node: $0.node, kind: $0.kind.rawValue,
                                                                                  file: $0.url?.lastPathComponent) }
            return .init(id: tab.id, name: tab.name, file: tab.fileURL?.lastPathComponent,
                         active: m.activeChatID == nil && m.activeMovieID == nil && m.activeObjectID == nil && tab.id == m.activeTabID,
                         edited: tab.isDirty, running: tab.id == m.runningDocID, nodes: nodes, links: links, outputs: outputs)
        }
    }

    package static func results(_ m: AppModel) -> (listed: [AIStudioGraphContent.Result], count: Int) {
        let listed = m.history.prefix(AIStudioGraphContent.resultLimit).map { item in
            AIStudioGraphContent.Result(file: item.workflow.map { "\($0)/\(item.url.lastPathComponent)" } ?? item.url.lastPathComponent,
                                        kind: item.kind.rawValue, prompt: item.prompt, favorite: item.isFavorite,
                                        workflow: item.workflow, date: item.date)
        }
        return (Array(listed), m.history.count)
    }

    package static func chats(_ m: AppModel) -> [AIStudioGraphContent.Chat] {
        m.chats.map { c in
            let t = c.transcript
            let type = c.agentKind?.rawValue ?? (t.characterIDs?.isEmpty == false ? "character" : "chat")
            return .init(id: c.id, title: c.title, type: type, model: t.modelID, turns: t.turns.count, streaming: c.isStreaming,
                         active: c.id == m.activeChatID, project: t.projectPath, characters: t.characterIDs ?? [],
                         object: t.object3D)
        }
    }

    package static func characters(_ m: AppModel) -> [AIStudioGraphContent.Character] {
        m.characters.map { .init(id: $0.id, name: $0.name, age: $0.age, gender: $0.gender, portraits: $0.portraits.count, voice: $0.voice) }
    }

    package static func movies(_ m: AppModel) -> [AIStudioGraphContent.Movie] {
        m.movies.map { doc in
            let p = doc.movie
            let shots = Dictionary(grouping: p.shots, by: \.scene).mapValues(\.count)
            return .init(id: doc.id, title: p.title, stage: doc.stage.rawValue,
                         approved: p.approved.map(\.rawValue).sorted(), characters: p.characters.map(\.name),
                         scenes: p.scenes.map { .init(id: $0.id, heading: $0.heading, shots: shots[$0.id] ?? 0) },
                         active: doc.id == m.activeMovieID, job: doc.job?.title)
        }
    }

    package static func objects(_ m: AppModel) -> [AIStudioGraphContent.Object3D] {
        m.objects.map { doc in
            let p = doc.project
            return .init(id: doc.id, name: p.name, versions: p.versions.count, current: p.current, concepts: p.concepts.count,
                         chat: p.chatID, active: doc.id == m.activeObjectID, job: doc.job?.title)
        }
    }

    static func status(_ state: NodeRunState?) -> String {
        switch state {
        case nil: return ""
        case .pending: return "pending"
        case .running(let step, let total): return total > 0 ? "running \(step)/\(total)" : "running"
        case .cached: return "cached"
        case .done: return "done"
        case .failed(let message): return "failed: \(message.prefix(80))"
        }
    }

    // MARK: - Providers

    /// The open workflows and the history. Its stamp is the snapshot itself: reading it is cheap, building the
    /// fragment again is what the stamp saves.
    final class WorkflowsProvider: AppGraphProvider {
        let key = "aistudio.workflows"
        private var read: (workflows: [AIStudioGraphContent.Workflow], results: [AIStudioGraphContent.Result], count: Int)?

        func stamp() async -> AppGraphStamp? {
            guard let m = AIStudioGraph.model() else { read = nil; return AppGraphStamp("no model") }
            let results = AIStudioGraph.results(m)
            read = (AIStudioGraph.workflows(m), results.listed, results.count)
            return AppGraphStamp(read!.workflows, read!.results, read!.count)
        }

        func contribute(into builder: inout AppGraphBuilder) async {
            guard let read else { return }
            AIStudioGraphContent.workflows(read.workflows, results: read.results, total: read.count, into: &builder)
        }
    }

    /// AIStudio's own chats.
    final class ChatsProvider: AppGraphProvider {
        let key = "aistudio.chats"
        private var read: [AIStudioGraphContent.Chat]?

        func stamp() async -> AppGraphStamp? {
            guard let m = AIStudioGraph.model() else { read = nil; return AppGraphStamp("no model") }
            read = AIStudioGraph.chats(m)
            return AppGraphStamp(read!)
        }

        func contribute(into builder: inout AppGraphBuilder) async {
            guard let read else { return }
            AIStudioGraphContent.chats(read, into: &builder)
        }
    }

    /// The studios' documents: characters, movies, 3D objects.
    final class StudiosProvider: AppGraphProvider {
        let key = "aistudio.studios"
        private var read: (characters: [AIStudioGraphContent.Character], movies: [AIStudioGraphContent.Movie],
                           objects: [AIStudioGraphContent.Object3D])?

        func stamp() async -> AppGraphStamp? {
            guard let m = AIStudioGraph.model() else { read = nil; return AppGraphStamp("no model") }
            read = (AIStudioGraph.characters(m), AIStudioGraph.movies(m), AIStudioGraph.objects(m))
            return AppGraphStamp(read!.characters, read!.movies, read!.objects)
        }

        func contribute(into builder: inout AppGraphBuilder) async {
            guard let read else { return }
            AIStudioGraphContent.studios(characters: read.characters, movies: read.movies, objects: read.objects, into: &builder)
        }
    }
}
