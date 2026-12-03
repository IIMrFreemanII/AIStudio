import AIStudioLibrary
import Foundation
import GraphRuntime
import MovieCore
import NodesRemote
import Observation

/// The 3D objects feature: the open objects and the saved list, and everything done to them (Objects3DModel+Objects,
/// +Views, +Retopo). The app owns one and is its host: the library folders, cloud graph runs and their costs, what is
/// in front, and the object's agent chat, which lives with the app's other chats.
@MainActor @Observable
package final class Objects3DModel {
    /// Open 3D objects (loaded, in the Window menu's list).
    package var objects: [Object3DDocument] = []
    /// Saved 3D objects, newest first (3D Objects panel).
    package var objectSummaries: [Object3DSummary] = []
    /// Set by the app right after it makes this model (the app owns it, so the reference is weak).
    @ObservationIgnored package weak var host: (any Objects3DHost)!

    package init() {}

    /// The 3D object in front (nil: a chat, movie or workflow is); the host keeps what's in front consistent.
    package var activeObjectID: UUID? {
        get { host.activeObjectID }
        set { host.activeObjectID = newValue }
    }
    package var activeObject: Object3DDocument? { objects.first { $0.id == activeObjectID } }
}

/// What the 3D objects feature needs from the app.
@MainActor
package protocol Objects3DHost: AnyObject {
    /// The library's folders (objects live in `library.objects`).
    var library: LibraryPaths { get }
    /// Messages for the app's error alert.
    var lastError: String? { get set }
    /// The object in front; setting it brings the object forward (and the chat, movie or workflow back).
    var activeObjectID: UUID? { get set }
    var activeChatID: UUID? { get }
    var activeMovieID: UUID? { get }
    /// False for throwaway models (snapshots, tests): nothing is remembered for the next launch.
    var persistsSettings: Bool { get }
    /// A smoke test or another automated run: deletions skip the Trash, open objects aren't remembered.
    var isAutomatedRunNow: Bool { get }
    /// Drops a closed object from what was in front (⌃Tab history).
    func leaveFront(object id: UUID)

    /// Whether a GPU server is connected (cloud jobs need one).
    var hasGPUServer: Bool { get }
    /// What running `tasks` would cost on the GPU servers.
    func workflowRunEstimate(tasks: [String], workflow: String) async -> CostEstimate
    /// Runs a graph on the GPU servers without a tab: the files it saved and the jobs it ran.
    func runObjectGraph(_ graph: Graph, title: String, progress: @escaping @MainActor (String) -> Void) async throws
        -> Object3DGraphRun
    /// Books GPU jobs into the app's spend; their cost in dollars when known.
    func recordObjectJobs(_ jobs: [RemoteJobRecord]) -> Double?

    /// The object's agent chat: opened with the object, closed and saved with it, deleted with it.
    func openAgentChat(_ doc: Object3DDocument)
    func closeAgentChat(_ doc: Object3DDocument)
    func deleteAgentChat(_ doc: Object3DDocument?, chatID: UUID?)
    /// The object was renamed: the chat's title follows ("<name> · Agent") unless it was changed by hand.
    func renameAgentChat(_ doc: Object3DDocument, from old: String, to new: String)
    /// Cost-sheet notes about the agent's language model staying up while a job runs.
    func agentLLMNotes(_ doc: Object3DDocument) -> [String]
    /// Whether the agent is replying (nil: the object has no agent chat).
    func agentIsBusy(_ doc: Object3DDocument) -> Bool?
    /// Sends `text` to the object's agent as if typed.
    func askAgent(_ doc: Object3DDocument, _ text: String)
}

/// A graph run's files and GPU jobs.
package struct Object3DGraphRun {
    package var models: [URL]
    package var images: [URL]
    package var jobs: [RemoteJobRecord]

    package init(models: [URL], images: [URL], jobs: [RemoteJobRecord]) {
        self.models = models; self.images = images; self.jobs = jobs
    }
}
