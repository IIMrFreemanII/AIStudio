import AppKit
import Foundation
import GraphRuntime
import Observation

/// One output a node produced in a run: shown on the node, in the results pane and in the viewer.
package struct NodeResult: Identifiable {
    package let id = UUID()
    let node: String
    package let kind: MediaKind
    package let image: CGImage?
    package let url: URL?
    var isPreview = false
    var date = Date()

    package init(node: String, kind: MediaKind, image: CGImage?, url: URL?, isPreview: Bool = false, date: Date = Date()) {
        self.node = node; self.kind = kind; self.image = image; self.url = url; self.isPreview = isPreview; self.date = date
    }
}

/// One open workflow tab: its graph, editor state, undo history and the results of the runs it queued.
@MainActor @Observable
package final class WorkflowDocument: Identifiable {
    package let id: UUID
    package var name: String
    /// The workflow file it was opened from or saved to (nil: never saved).
    package var fileURL: URL?
    /// The preset it started from, if any.
    package var presetID: String?
    /// Where its runs go: "local" or a server connection id (the toolbar's run target).
    package var backendID: String = BackendID.local

    package var graph: Graph
    /// The graph as last saved (or as the tab was created); `isDirty` compares against it.
    var cleanGraph: Graph
    var selection: Set<String> = []
    /// Subgraph instances entered in the editor, outermost first (empty = the top-level graph).
    var editingPath: [String] = []
    /// The group selected in the editor, if any (at the current editing level).
    var selectedGroup: String?
    /// Its graph helper chat (docked next to the graph), once it has one.
    var helperChatID: UUID?
    /// Each tab has its own undo history.
    @ObservationIgnored package let undoManager = UndoManager()

    // MARK: run results

    var nodeStates: [String: NodeRunState] = [:]
    /// Status lines of nodes in the run in progress ("Starting GPU 0:41").
    package var nodeStatus: [String: String] = [:]
    /// The live step preview of the run in progress, and the node sending it.
    var previewImage: CGImage?
    var previewNode: String?
    /// The latest result of each output node (flattened node id).
    package var nodeResults: [String: NodeResult] = [:]
    /// Every result this tab produced, oldest first (the viewer steps through them).
    package var outputs: [NodeResult] = []
    /// The result shown in the results pane and viewer.
    package var displayedImage: CGImage?
    package var displayedURL: URL?
    var displayedMediaURL: URL?
    var displayedMediaKind: MediaKind = .image
    /// A/B compare: the image shown against the displayed one.
    var compareURL: URL?
    var compareImage: CGImage?

    // MARK: editor & session

    /// Zoom and pan of the graph editor, kept while the tab is in the background.
    @ObservationIgnored package var viewport: (zoom: CGFloat, pan: CGSize)?
    /// The canvas size when `viewport` was last saved, so a differently sized canvas can keep the same centre.
    @ObservationIgnored var viewportSize: CGSize?
    /// The graph last written as this tab's draft.
    @ObservationIgnored var lastDraft: Graph?

    package var isDirty: Bool { graph != cleanGraph }
    var isUntitled: Bool { fileURL == nil }

    init(id: UUID = UUID(), name: String, graph: Graph, fileURL: URL? = nil, presetID: String? = nil,
         cleanGraph: Graph? = nil) {
        self.id = id
        self.name = name
        self.graph = graph
        self.cleanGraph = cleanGraph ?? graph
        self.fileURL = fileURL
        self.presetID = presetID
    }

    func markSaved(to url: URL) {
        fileURL = url
        name = url.deletingPathExtension().lastPathComponent
        cleanGraph = graph
    }

    /// Records a finished run's outputs.
    func record(_ outputs: [EngineOutput]) {
        for out in outputs {
            let r = NodeResult(node: out.node, kind: out.kind, image: out.image, url: out.url, isPreview: out.isPreview)
            nodeResults[out.node] = r
            self.outputs.append(r)
        }
        if self.outputs.count > 200 { self.outputs.removeFirst(self.outputs.count - 200) }
        if let out = outputs.last {
            displayedImage = out.image
            displayedURL = out.url
            displayedMediaURL = out.kind == .image ? nil : out.url
            displayedMediaKind = out.kind
        }
    }
}
