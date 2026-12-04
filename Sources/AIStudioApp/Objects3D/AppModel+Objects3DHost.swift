import AIStudioLibrary
import GraphRuntime
import MovieCore
import MovieStudio
import NodesRemote
import Objects3D
import PromptStudio
import SwiftUI
import ChatKit

/// The app as the 3D objects feature's host: the library, graph runs and their costs, what's in front, and the
/// object's agent chat (Object3DChat), which lives with the app's other chats.
extension AppModel: Objects3DHost {
    /// Where saved objects live (the feature's store, for the welcome page, chats and agents).
    package var objectStore: Object3DStore { objects3D.objectStore }
    package var persistsSettings: Bool { persistSettings }
    package var isAutomatedRunNow: Bool { Self.isAutomatedRun }
    package func leaveFront(object id: UUID) { leaveFront(.object3d(id)) }
    package var hasGPUServer: Bool { !connections.gpuServers.isEmpty }

    package func runObjectGraph(_ graph: Graph, title: String, progress: @escaping @MainActor (String) -> Void) async throws
        -> Object3DGraphRun
    {
        let (outputs, jobs) = try await runHeadlessGraph(graph: graph, title: title, progress: progress)
        return Object3DGraphRun(models: outputs.filter { $0.kind == .model3d }.compactMap(\.url),
                                images: outputs.filter { $0.kind == .image }.compactMap(\.url), jobs: jobs)
    }

    package func recordObjectJobs(_ jobs: [RemoteJobRecord]) -> Double? { recordGPUJobs(jobs) }

    package func openAgentChat(_ doc: Object3DDocument) { objectChat(doc) }
    package func closeAgentChat(_ doc: Object3DDocument) { closeObjectChat(doc) }

    package func deleteAgentChat(_ doc: Object3DDocument?, chatID: UUID?) {
        if let doc, let chat = doc.chat {
            chatsModel.stopReply(chat)
            helperChats.removeAll { $0 === chat }
            doc.chat = nil
        }
        if let chatID {
            chatsModel.chatStore.delete(chatID, useTrash: !Self.isAutomatedRun)
            chatsModel.reloadChats()
        }
    }

    package func renameAgentChat(_ doc: Object3DDocument, from old: String, to new: String) {
        if let chat = doc.chat, chat.transcript.title == "\(old) · Agent" { chat.transcript.title = "\(new) · Agent" }
    }

    /// When the object's agent chat has its language model running: it stays up (and billed) while the job runs,
    /// since the agent waits for the result. The real run on 2026-12-01 spent more on that H100 than on the 3D work.
    package func agentLLMNotes(_ doc: Object3DDocument) -> [String] {
        guard let key = doc.chat?.modelKey, let s = llm.status(key), s.isActive else { return [] }
        let name = llm.model(key)?.name ?? key.modelID
        var note = "The agent's language model (\(name)\(s.gpu.map { ", \($0)" } ?? "")) stays up while this runs"
        if let p = s.usdPerSecond, p > 0 { note += ", about \(CostEstimate.format(p * 60)) a minute, not counted above" }
        if let c = s.costUSD, c > 0 { note += "; it has used \(CostEstimate.format(c)) so far" }
        return [note + "."]
    }

    package func agentIsBusy(_ doc: Object3DDocument) -> Bool? { doc.chat.map(\.isStreaming) }

    package func askAgent(_ doc: Object3DDocument, _ text: String) {
        if let chat = doc.chat { chatsModel.sendText(chat, text) }
    }
}

extension Object3DDocument {
    /// The object's agent chat, typed (the feature library keeps it as an opaque handle).
    package var chat: ChatDocument? {
        get { agentChat as? ChatDocument }
        set { agentChat = newValue }
    }
}

extension View {
    /// Puts the app model in the environment along with the feature models it owns, so views from the feature
    /// libraries (3D objects, characters, movies, prompt tools) find theirs. Preferred over SwiftUI's generic `environment(_:)` for an AppModel, so
    /// every `.environment(model)` gets both, in the app and in the libraries above it (the Studio agent, smokes).
    package func environment(_ model: AppModel) -> some View {
        environment(Optional(model)).environment(Optional(model.objects3D)).environment(Optional(model.charactersModel))
            .environment(Optional(model.moviesModel)).environment(Optional(model.promptsModel))
            .environment(Optional(model.chatsModel))
    }
}
