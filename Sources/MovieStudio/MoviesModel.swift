import AIStudioLibrary
import Agent
import CoreGraphics
import Foundation
import MovieCore
import NodesRemote
import Observation

/// Movie Studio: the open movies and the saved list, and every stage from the idea to the export (MoviesModel+Store,
/// +Art, +Sound, +Video, +Viewer, +Templates) with its pages. The app owns one and is its host: the library folders,
/// the GPU servers and graph runs, the chat models that write, the full-window viewer and the 4K upscaler.
@MainActor @Observable
package final class MoviesModel {
    /// Open movies (loaded, in the Window menu's list).
    package var movies: [MovieDocument] = []
    /// Saved movies, newest first (Movies panel).
    package var movieSummaries: [MovieSummary] = []

    /// The most renders a movie runs at once, whatever the server allows.
    package static let maxParallel = 4

    /// Set by the app right after it makes this model (the app owns it, so the reference is weak).
    @ObservationIgnored package weak var host: (any MoviesHost)!

    package init() {}

    /// The movie in front (nil: a chat, object or workflow is); the app keeps one thing in front at a time.
    package var activeMovieID: UUID? {
        get { host.activeMovieID }
        set { host.activeMovieID = newValue }
    }
    package var activeMovie: MovieDocument? { movies.first { $0.id == activeMovieID } }

    package var library: LibraryPaths { host.library }
    package var isAutomatedRun: Bool { host.isAutomatedRunNow }
    package var gpuTimingsURL: URL { host.gpuTimingsURL }
}

/// What Movie Studio needs from the app.
@MainActor
package protocol MoviesHost: AnyObject {
    var library: LibraryPaths { get }
    var isAutomatedRunNow: Bool { get }
    /// Whether open movies are remembered for the next launch (off in snapshots and tests).
    var persistSettings: Bool { get }
    var activeMovieID: UUID? { get set }
    var activeChatID: UUID? { get }
    var lastError: String? { get set }
    /// A movie closed: whatever was in front before it comes back.
    func leaveFront(movie id: UUID)
    /// Opens a graph file as a workflow tab (a stage's template, to edit).
    func openWorkflow(_ url: URL)

    /// The full-window viewer: shows these files; whether it's open (players pause under it).
    func showInViewer(urls: [URL], index: Int, titles: [String])
    var isViewerOpen: Bool { get }
    /// The Studio agent's request to scroll a card into view (`target` is its scroll id; `id` changes per request).
    var studioScrollRequest: (target: String, id: UUID)? { get }

    /// The connected GPU servers, in order, and what one runs (nil while unknown or offline); `testServer` asks again.
    var gpuServerIDs: [String] { get }
    func gpuInfo(_ server: String) -> GPUServerInfo?
    func testServer(_ id: String) async
    /// The measured GPU job timings (prices and warm models).
    var gpuTimingsURL: URL { get }
    /// Runs a movie template on the GPU servers without a tab: the pictures and files it made, and its jobs.
    func runMovieTemplate(template: MovieTemplate, render: MovieArt.Render, title: String,
                          progress: @escaping @MainActor (String) -> Void) async throws -> MovieGraphRun
    /// Books GPU jobs into the app's spend (`work`: a job's size when it isn't its picture's megapixels); their cost.
    func recordGPUJobs(_ records: [RemoteJobRecord], work: Double?) -> Double?
    /// Makes the 4K copies of the chosen clips a 4K export needs, behind a cost sheet; false: cancelled or failed.
    func prepare4K(_ doc: MovieDocument, fast: Bool, sequence: String?) async -> Bool

    /// The chat models that can write a movie (picker order), and asking the servers for them again.
    var writerModels: [MovieWriterModel] { get }
    func refreshWriterModels() async
    /// What the app knows about a writer (nil: not on its server, as far as the app knows), and asking its server
    /// about it again (the model list when it's unknown, then its state).
    func writer(_ m: MovieLLM) -> MovieWriterModel?
    func refreshWriter(_ m: MovieLLM) async
    /// A client for the writer's server (nil: not connected).
    func writerClient(_ m: MovieLLM) -> (any ChatStreaming)?
    /// A writing job started (the chat models' keep-warm clock).
    func noteWriterActivity()
}

/// A chat model that can write a movie, with what its cost sheet needs.
package struct MovieWriterModel {
    package var llm: MovieLLM
    /// "Model · GPU · server", for the picker.
    package var title: String
    package var name: String
    package var gpu: String
    package var usdPerSecond: Double
    package var warm: Bool
    package var coldStartSeconds: Double?
    package var idleSeconds: Double

    package init(llm: MovieLLM, title: String, name: String, gpu: String, usdPerSecond: Double, warm: Bool,
                 coldStartSeconds: Double?, idleSeconds: Double) {
        self.llm = llm; self.title = title; self.name = name; self.gpu = gpu; self.usdPerSecond = usdPerSecond
        self.warm = warm; self.coldStartSeconds = coldStartSeconds; self.idleSeconds = idleSeconds
    }
}

/// A graph run's pictures, files (with their media kind: "image", "audio", "video") and GPU jobs.
package struct MovieGraphRun {
    package var images: [CGImage]
    package var files: [(kind: String, url: URL)]
    package var jobs: [RemoteJobRecord]

    package init(images: [CGImage], files: [(kind: String, url: URL)], jobs: [RemoteJobRecord]) {
        self.images = images; self.files = files; self.jobs = jobs
    }

    package func file(_ kind: String) -> URL? { files.first { $0.kind == kind }?.url }
}
