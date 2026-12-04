import AIStudioLibrary
import Agent
import Characters
import Foundation
import GraphRuntime
import LLMClient
import MovieCore
import NodesRemote
import Observation

/// The prompt tools: the Prompt Builder (its sheet and window, previews), the headless Prompt Engine (sessions, the
/// node's hook, try cards) and the tools the engine, prompt chats and the Studio agent share. The app owns one and is
/// its host: the library folders, the GPU servers and graph runs, the chat models, the Models library and characters,
/// and the chats and tabs the tools open. Prompt chats themselves stay in the app.
@MainActor @Observable
package final class PromptsModel {
    package typealias Companion = CharactersModel.Companion

    /// The Prompt Engine's cost sheet in the main window (a node's run, or a session without its own sheet).
    package var promptEngineGate: CostGate?
    /// The Prompt Engine node's running session, and a scripted model for tests.
    package var promptEngineNodeSession: PromptEngineSession?
    @ObservationIgnored package var promptEngineNodeClient: (any ChatStreaming)?
    /// The Prompt Builder sheet's target (a node or chat it writes for), nil while closed.
    package var promptBuilderTarget: PromptBuilderTarget?

    /// Set by the app right after it makes this model (the app owns it, so the reference is weak).
    @ObservationIgnored package weak var host: (any PromptsHost)!

    package init() {}

    package var library: LibraryPaths { host.library }
    package var persistSettings: Bool { host.persistSettings }
    package var isAutomatedRun: Bool { host.isAutomatedRunNow }
    package var gpuTimingsURL: URL { host.gpuTimingsURL }
    package var gpuServerIDs: [String] { host.gpuServerIDs }
    package func gpuInfo(_ server: String) -> GPUServerInfo? { host.gpuInfo(server) }
    package func testServer(_ id: String) async { await host.testServer(id) }
    package func recordGPUJobs(_ records: [RemoteJobRecord], work: Double? = nil) -> Double? {
        host.recordGPUJobs(records, work: work)
    }
    /// The Models library (nil before the model store is up).
    package var loraLibrary: (any CharacterLoRALibrary)? { host.loraLibrary }
    package var charactersModel: CharactersModel { host.charactersModel }
    package func character(_ id: UUID) -> CharactersModel.Companion? { charactersModel.character(id) }
    package var characters: [CharactersModel.Companion] { charactersModel.characters }

    /// Runs a template on the GPU servers without a tab: what it made, and its jobs.
    package func runHeadlessGraph(template: MovieTemplate, render: MovieArt.Render, title: String,
                                  progress: @escaping @MainActor (String) -> Void = { _ in })
        async throws -> (outputs: CharacterGraphRun, jobs: [RemoteJobRecord])
    {
        let run = try await host.runCharacterGraph(template: template, render: render, title: title, progress: progress)
        return (run, run.jobs)
    }
}

/// What the prompt tools need from the app.
@MainActor
package protocol PromptsHost: AnyObject {
    var library: LibraryPaths { get }
    var persistSettings: Bool { get }
    var isAutomatedRunNow: Bool { get }

    /// The connected GPU servers, in order, and what one runs (nil while unknown or offline); `testServer` asks again.
    var gpuServerIDs: [String] { get }
    func gpuInfo(_ server: String) -> GPUServerInfo?
    func testServer(_ id: String) async
    var gpuTimingsURL: URL { get }
    /// Runs a movie-style template without a tab, and books GPU jobs into the app's spend.
    func runCharacterGraph(template: MovieTemplate, render: MovieArt.Render, title: String,
                           progress: @escaping @MainActor (String) -> Void) async throws -> CharacterGraphRun
    func recordGPUJobs(_ records: [RemoteJobRecord], work: Double?) -> Double?

    /// The Models library's fine-tunes and LoRAs, and the saved characters.
    var loraLibrary: (any CharacterLoRALibrary)? { get }
    var charactersModel: CharactersModel { get }

    /// The chat models on the GPU servers: their listings, one model, a client for its server, and asking again.
    var llmListings: [String: LLMListing] { get }
    func llmModel(_ key: LLMKey) -> LLMModel?
    func llmClient(_ serverID: String) -> LLMServerClient?
    func refreshLLM(_ serverID: String) async
    func refreshAllLLMs() async
    /// Checks the first GPU server unless it's known to be online, waiting for a check already running.
    func checkGPUServer() async

    /// Opens a graph as a new workflow tab (a try, to run or change).
    func openWorkflowTab(_ graph: Graph, name: String)
}
