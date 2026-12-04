import AIStudioLibrary
import Agent
import Foundation
import LLMClient
import MovieCore
import MovieStudio
import NodesRemote
import ChatKit

/// The app as Movie Studio's host: the library, front-most item, GPU servers and graph runs, the chat models that
/// write, the full-window viewer and the 4K upscaler.
extension AppModel: MoviesHost {
    /// The saved movies' folders (Movie Studio's; for the welcome page, agents and smokes).
    package var movieStore: MovieStore { moviesModel.movieStore }

    package func leaveFront(movie id: UUID) { leaveFront(.movie(id)) }

    package func openWorkflow(_ url: URL) { open(url) }

    package func showInViewer(urls: [URL], index: Int, titles: [String]) {
        chatViewer = ChatViewerItem(urls: urls, index: index, titles: titles)
    }

    package var isViewerOpen: Bool { chatViewer != nil }

    package var studioScrollRequest: (target: String, id: UUID)? { studio.scrollRequest }

    package func testServer(_ id: String) async { await connections.test(id) }

    package func runMovieTemplate(template: MovieTemplate, render: MovieArt.Render, title: String,
                                  progress: @escaping @MainActor (String) -> Void) async throws -> MovieGraphRun {
        let (outputs, jobs) = try await runHeadlessGraph(template: template, render: render, title: title, progress: progress)
        return MovieGraphRun(images: outputs.filter { $0.kind == .image }.compactMap(\.image),
                             files: outputs.compactMap { o in o.url.map { (o.kind.rawValue, $0) } }, jobs: jobs)
    }

    // MARK: writers

    package var writerModels: [MovieWriterModel] {
        llm.models.map { movieWriter(MovieLLM(serverID: $0.server.id, modelID: $0.model.id), $0.model, server: $0.server.name) }
    }

    package func refreshWriterModels() async { await llm.refreshAll() }

    package func writer(_ m: MovieLLM) -> MovieWriterModel? {
        guard let model = llm.model(LLMKey(serverID: m.serverID, modelID: m.modelID)) else { return nil }
        let server = connections.connections.first { $0.id == m.serverID }?.name ?? m.serverID
        return movieWriter(m, model, server: server)
    }

    package func refreshWriter(_ m: MovieLLM) async {
        let key = LLMKey(serverID: m.serverID, modelID: m.modelID)
        if llm.model(key) == nil { await llm.refresh(m.serverID) }
        if llm.model(key) != nil { await llm.refreshStatus(key) }
    }

    package func writerClient(_ m: MovieLLM) -> (any ChatStreaming)? { llm.client(m.serverID)?.chat }

    package func noteWriterActivity() { llm.lastActivity = Date() }

    private func movieWriter(_ m: MovieLLM, _ model: LLMModel, server: String) -> MovieWriterModel {
        let status = llm.status(LLMKey(serverID: m.serverID, modelID: m.modelID))
        return MovieWriterModel(
            llm: m, title: "\(model.name) · \(model.gpuLabel) · \(server)", name: model.name, gpu: model.gpuLabel,
            usdPerSecond: status?.usdPerSecond ?? MovieCost.price(gpu: model.gpu, count: model.count) ?? 0,
            warm: status?.state == "ready", coldStartSeconds: status?.coldStart?.typicalSeconds,
            idleSeconds: status?.idleSeconds ?? 180)
    }
}
