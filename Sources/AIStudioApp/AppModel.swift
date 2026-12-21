import AppKit
import Foundation
import CharacterCore
import ChatKit
import MovieCore
import MovieStudio
import GraphRuntime
import ImageIO
import Agent
import MLXDiffusionCore
import AIStudioLibrary
import NodesRemote
import NodesStandard
import Observation
import Objects3D
import Characters
import PromptStudio

package enum NodeRunState: Equatable {
    case pending
    case running(step: Int, total: Int)
    case cached
    case done(seconds: Double, peakMemory: Int?)
    case failed(String)
}

package struct QueueItem: Identifiable, Equatable {
    package enum Status: Equatable {
        case pending
        case running(step: Int, total: Int)
        case done(seconds: Double)
        case failed(String)
        case cancelled
    }

    package let id = UUID()
    package let graph: Graph
    package let title: String
    let seed: Int?
    package var status: Status = .pending
    /// What the running node says it is doing ("Starting GPU 0:41").
    var statusText: String? = nil
    /// Set for the cells of an XY plot: which plot, and the cell index (row-major).
    package var groupID: UUID? = nil
    package var cell: Int? = nil
    /// The tab that queued it (its results and node states go there), and that tab's name at the time.
    var docID: UUID? = nil
    var workflow: String = ""
    /// Where it runs: "local" or a server connection id.
    var backendID: String = BackendID.local

    package static func == (a: QueueItem, b: QueueItem) -> Bool { a.id == b.id && a.status == b.status }

    package var isFinished: Bool {
        switch status {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }
}

package struct HistoryItem: Identifiable, Hashable {
    package let url: URL
    let date: Date
    package var kind: MediaKind = .image
    /// The first Text Encode prompt from the embedded graph (filled in the background).
    package var prompt: String?
    package var isFavorite = false
    /// The workflow subfolder it was saved in (nil: the output folder itself).
    package var workflow: String? = nil
    package var id: URL { url }

    package init(url: URL, date: Date, kind: MediaKind = .image, prompt: String? = nil, isFavorite: Bool = false,
                 workflow: String? = nil) {
        self.url = url; self.date = date; self.kind = kind; self.prompt = prompt; self.isFavorite = isFavorite
        self.workflow = workflow
    }
}

@MainActor @Observable
package final class AppModel {
    // MARK: tabs

    /// The open workflows, in tab order; there is always at least one.
    package var tabs: [WorkflowDocument]
    /// The active workflow; choosing one brings it in front of a chat.
    package var activeTabID: UUID {
        didSet {
            if activeTabID != oldValue { activeChatID = nil; activeMovieID = nil; activeObjectID = nil; welcomeInFront = false }
            chatsModel.markFrontViewed(); noteFront()
        }
    }
    package var active: WorkflowDocument { tabs.first { $0.id == activeTabID } ?? tabs[0] }
    package var activeUndoManager: UndoManager { active.undoManager }

    // MARK: chats

    /// Chats (their own library); this model is its host (AppModel+ChatsHost).
    package let chatsModel = ChatsModel()
    /// Loaded chats: the recent ones (`isRecent`) and hidden sessions that are still working.
    package var chats: [ChatDocument] {
        get { chatsModel.chats }
        set { chatsModel.chats = newValue }
    }
    /// The characters feature (its own library); this model is its host (AppModel+CharactersHost).
    package let charactersModel = CharactersModel()
    /// Saved characters (CharacterCore), newest first.
    package var characters: [CharacterCore.Character] {
        get { charactersModel.characters }
        set { charactersModel.characters = newValue }
    }
    package var showCharacterGallery: Bool {
        get { charactersModel.showCharacterGallery }
        set { charactersModel.showCharacterGallery = newValue }
    }
    package var editingCharacter: CharacterEdit? {
        get { charactersModel.editingCharacter }
        set { charactersModel.editingCharacter = newValue }
    }
    /// The step-by-step creator of a new character (File › New Character Chat… › New Character).
    package var creatingCharacter: CharacterEdit? {
        get { charactersModel.creatingCharacter }
        set { charactersModel.creatingCharacter = newValue }
    }
    package var memoryCharacter: CharacterRef? {
        get { charactersModel.memoryCharacter }
        set { charactersModel.memoryCharacter = newValue }
    }
    /// The chat in front of the graph (nil: the active workflow is in front).
    package var activeChatID: UUID? {
        didSet {
            if activeChatID != nil, activeMovieID != nil { activeMovieID = nil }
            if activeChatID != nil, activeObjectID != nil { activeObjectID = nil }
            if activeChatID != nil, welcomeInFront { welcomeInFront = false }
            chatsModel.markFrontViewed(); noteFront()
        }
    }
    /// What was in front, most recent first (⌃Tab goes back to the one before).
    var frontHistory: [FrontItem] = []
    package var activeChat: ChatDocument? { chats.first { $0.id == activeChatID } }

    // MARK: movies

    /// Movie Studio (its own library); this model is its host (AppModel+MoviesHost).
    package let moviesModel = MoviesModel()
    /// Open movies (loaded, in the Window menu's list).
    package var movies: [MovieDocument] {
        get { moviesModel.movies }
        set { moviesModel.movies = newValue }
    }
    /// The movie in front (nil: a chat or the active workflow is).
    package var activeMovieID: UUID? {
        didSet {
            if activeMovieID != nil, activeChatID != nil { activeChatID = nil }
            if activeMovieID != nil, activeObjectID != nil { activeObjectID = nil }
            if activeMovieID != nil, welcomeInFront { welcomeInFront = false }
            noteFront()
        }
    }
    /// The 3D objects feature (its own library); this model is its host (AppModel+Objects3DHost).
    package let objects3D = Objects3DModel()
    /// Open 3D objects (loaded, in the Window menu's list).
    package var objects: [Object3DDocument] {
        get { objects3D.objects }
        set { objects3D.objects = newValue }
    }
    /// The 3D object in front (nil: a chat, movie or the active workflow is).
    package var activeObjectID: UUID? {
        didSet {
            if activeObjectID != nil, activeChatID != nil { activeChatID = nil }
            if activeObjectID != nil, activeMovieID != nil { activeMovieID = nil }
            if activeObjectID != nil, welcomeInFront { welcomeInFront = false }
            noteFront()
        }
    }
    package var activeObject: Object3DDocument? { objects.first { $0.id == activeObjectID } }
    /// Saved 3D objects, newest first (3D Objects panel).
    package var objectSummaries: [Object3DSummary] {
        get { objects3D.objectSummaries }
        set { objects3D.objectSummaries = newValue }
    }
    /// The welcome page is in front (over the active workflow, which stays open behind it).
    package var welcomeInFront = false {
        didSet {
            guard welcomeInFront != oldValue else { return }
            if welcomeInFront { activeChatID = nil; activeMovieID = nil; activeObjectID = nil }
            noteFront()
        }
    }
    package var activeMovie: MovieDocument? { movies.first { $0.id == activeMovieID } }
    /// Saved movies, newest first (Movies panel).
    package var movieSummaries: [MovieSummary] {
        get { moviesModel.movieSummaries }
        set { moviesModel.movieSummaries = newValue }
    }
    /// The active workflow is in front (no chat, movie or welcome page over it): its toolbar, inspector and helper show.
    package var workflowInFront: Bool { activeChat == nil && activeMovie == nil && activeObject == nil && !welcomeInFront }
    /// The graph helpers of workflow tabs, while open (docked, not tabs).
    package var helperChats: [ChatDocument] = []
    /// The Studio agent (its own library above the app; `main.swift` sets the factory): its floating panel, the focus
    /// it shows in this window, and its gate.
    @ObservationIgnored package private(set) lazy var studio: any StudioAgentPort = Self.makeStudioAgent?(self) ?? NoStudioAgent()
    /// Makes the Studio agent for a model (set once at launch, before the first model).
    package nonisolated(unsafe) static var makeStudioAgent: (@MainActor (AppModel) -> any StudioAgentPort)?
    /// The cost sheet of a workflow run the Studio agent started on the cloud GPU (Run or Cancel is the user's).
    package var studioRunGate: CostGate?
    /// The prompt tools (their own library); this model is their host (AppModel+PromptsHost).
    package let promptsModel = PromptsModel()
    /// The prompt engine's cost sheet before a draft (`PromptEngineSession.approve`).
    package var promptEngineGate: CostGate? {
        get { promptsModel.promptEngineGate }
        set { promptsModel.promptEngineGate = newValue }
    }
    /// The prompt chat docked beside the graph for one node (a node's builder sheet › Engine Chat…); also in
    /// `helperChats`, so its status and saving work like a helper's.
    package var promptDock: ChatDocument?
    /// The Prompt Engine node's run in progress (its cost sheets go to `promptEngineGate`).
    package var promptEngineNodeSession: PromptEngineSession? {
        get { promptsModel.promptEngineNodeSession }
        set { promptsModel.promptEngineNodeSession = newValue }
    }
    /// A scripted model for the Prompt Engine node's runs (the fake-server smoke test).
    package var promptEngineNodeClient: (any ChatStreaming)? {
        get { promptsModel.promptEngineNodeClient }
        set { promptsModel.promptEngineNodeClient = newValue }
    }
    /// The smoke test's scripted model for the Studio agent's workers (nil: the chat's own client).
    @ObservationIgnored package var studioWorkerClient: (any ChatStreaming)?
    /// The graph helper panel next to the graph.
    package var showHelper = AppDefaults.shared.bool(forKey: "showHelper") {
        didSet {
            if persistSettings && !Self.isAutomatedRun { AppDefaults.shared.set(showHelper, forKey: "showHelper") }
            // The helper and the engine chat share the spot beside the graph.
            if showHelper, promptDock != nil { closePromptDock() }
            chatsModel.markFrontViewed()
        }
    }
    /// Saved chats, newest first (Chats panel).
    package var chatSummaries: [ChatSummary] {
        get { chatsModel.chatSummaries }
        set { chatsModel.chatSummaries = newValue }
    }
    /// The LLMs on the GPU servers, and keeping a chat's model warm.
    package var llm: LLMCatalog { chatsModel.llm }

    // The active tab's document state, so editing code reads like there is one graph.
    package var graph: Graph {
        get { active.graph }
        set { active.graph = newValue }
    }
    package var selection: Set<String> {
        get { active.selection }
        set { active.selection = newValue }
    }
    package var editingPath: [String] {
        get { active.editingPath }
        set { active.editingPath = newValue }
    }
    package var selectedGroup: String? {
        get { active.selectedGroup }
        set { active.selectedGroup = newValue }
    }
    var documentURL: URL? { active.fileURL }
    /// Bumped on every undoable change, so the Undo / Redo menu items refresh.
    var undoRevision = 0

    // MARK: run state

    package var queue: [QueueItem] = []
    /// The tab whose job is running.
    var runningDocID: UUID?
    package var nodeStates: [String: NodeRunState] {
        get { active.nodeStates }
        set { active.nodeStates = newValue }
    }
    var previewImage: CGImage? {
        get { active.previewImage }
        set { active.previewImage = newValue }
    }
    package var displayedImage: CGImage? {
        get { active.displayedImage }
        set { active.displayedImage = newValue }
    }
    package var displayedURL: URL? {
        get { active.displayedURL }
        set { active.displayedURL = newValue }
    }
    /// A video or audio result shown in the results pane (nil for images).
    package var displayedMedia: (url: URL, kind: MediaKind)? {
        get { active.displayedMediaURL.map { ($0, active.displayedMediaKind) } }
        set { active.displayedMediaURL = newValue?.url; active.displayedMediaKind = newValue?.kind ?? .image }
    }
    var displayedMediaURL: URL? { active.displayedMediaURL }
    /// Models held in memory (refreshed with the memory gauge).
    var loadedModels: [LoadedModel] = []
    /// Share of RAM models may occupy before the least recently used is unloaded.
    var memoryBudget: Double = 0.8 {
        didSet {
            if persistSettings { AppDefaults.shared.set(memoryBudget, forKey: "memoryBudget") }
            let f = memoryBudget
            Task { await engine.setBudget(fraction: f) }
        }
    }
    package var lastError: String?
    package var history: [HistoryItem] = []
    package var randomizeSeed = true
    package var batchCount = 1
    package var showPalette = false
    var paletteLocation: GraphPoint?

    // MARK: engine state

    package var activeMemory: Int = 0
    var modelStatus: String = "Model not loaded"
    var modelLoading = false

    // MARK: graph editor requests

    /// A wire dropped on empty canvas, waiting for the palette to pick a node to connect.
    var pendingWire: PendingWire?

    // MARK: prompt assistant

    /// The assistant task in progress (Enhance / Describe), if any.
    package var assistantMode: PromptAssistant.Mode?
    /// The Text Encode node it writes into.
    var assistantNode: String?
    @ObservationIgnored var assistantTask: Task<Void, Never>?
    @ObservationIgnored var assistantRun: UUID?

    // MARK: batch & compare

    /// Prompt styles (built-in ones until edited); each Text Encode picks one (stored in the graph's metadata).
    package var styles: [PromptStyle] = PromptStyle.builtIn {
        didSet { if persistSettings, let d = try? JSONEncoder().encode(styles) { AppDefaults.shared.set(d, forKey: "promptStyles") } }
    }
    /// XY plots in progress, by group ID.
    @ObservationIgnored package var plots: [UUID: PlotJob] = [:]
    /// A/B compare: the image shown against the displayed one, and how.
    var compareURL: URL? {
        get { active.compareURL }
        set { active.compareURL = newValue }
    }
    var compareImage: CGImage? {
        get { active.compareImage }
        set { active.compareImage = newValue }
    }
    var compareMode: CompareMode = .split
    /// Prompts read from history PNGs, so reloads don't re-read files.
    @ObservationIgnored var promptCache: [URL: String] = [:]

    @ObservationIgnored package let engine = Engine()
    @ObservationIgnored package let registry = RemoteNodes.makeRegistry()
    @ObservationIgnored lazy var localBackend = LocalBackend(engine: engine)
    /// Runs movies' renders (sheets, keyframes) one at a time, outside the workflow queue.
    @ObservationIgnored lazy var movieRenderer = MovieRenderer()
    /// One running job per backend (a local and a remote run can overlap).
    @ObservationIgnored private var runTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private lazy var coalescer = EventCoalescer.engineEvents { [weak self] batch in
        guard let self else { return }
        for (item, event) in batch { self.handle(event, item: item) }
    }
    /// Server connections (Servers panel) and the run targets made from them.
    package let connections: ConnectionStore
    @ObservationIgnored private var memoryTimer: Timer?
    @ObservationIgnored var sessionTimer: Timer?
    @ObservationIgnored var lastManifest: SessionManifest?
    /// The model downloads/installs, for resolving presets' model folders (set by the window).
    @ObservationIgnored package weak var store: ModelStore?
    /// The Add from Link / Add File sheet, opened from a LoRA node's menu.
    var libraryRequest: LibraryAddRequest?
    /// The Add a Model from a Link sheet (language models on a GPU server).
    var llmAddRequest: LLMAddRequest? {
        get { chatsModel.llmAddRequest }
        set { chatsModel.llmAddRequest = newValue }
    }
    /// An installed model's GPUs and context sheet.
    var llmSettingsRequest: LLMSettingsRequest? {
        get { chatsModel.llmSettingsRequest }
        set { chatsModel.llmSettingsRequest = newValue }
    }

    // MARK: library

    /// Where workflows, presets and assets live.
    package let library: LibraryPaths
    /// The main window's alerts, drawn by its tree (`WindowAlerts`, phase 5.11).
    package let windowAlerts = WindowAlerts()
    /// Where model code asks (chats, characters, sessions, the side panel): the window's alerts, no SwiftUI.
    package var alerts: any AlertPresenting { windowAlerts }
    package var workflowTree: WorkflowFolder
    package var presets: [Preset] = []
    /// The files in the input folder (Assets › Input).
    package var assets: [AssetItem] = []
    /// The preset gallery sheet.
    package var showPresetGallery = false
    /// Set to open the Servers panel (from the run target menu).
    package var showServersPanel = false
    /// The results pane under the graph, and the full-window viewer.
    package var showResultsPane = true
    package var viewerResult: NodeResult?
    /// A chat's attachment or media shown full-window (MGChat's `ChatViewerView`).
    package var chatViewer: ChatViewerItem? {
        get { chatsModel.chatViewer }
        set { chatsModel.chatViewer = newValue }
    }
    /// An app-level cost sheet (the viewer's Upscale to 4K) and the status line of each file being upscaled.
    package var pendingCostGate: CostGate?
    package var upscaling: [URL: String] = [:]
    /// The Node Library asked the editor to add a node; Assets asked for a Load node for a file.
    package var nodeAddRequest: NodeAddRequest?
    var assetAddRequest: URL?
    package var showSavePresetSheet = false
    /// The Load Image node whose mask is being painted.
    package var maskEditorTarget: MaskEditorTarget?
    /// The node the Prompt Builder sheet writes into.
    package var promptBuilderTarget: PromptBuilderTarget? {
        get { promptsModel.promptBuilderTarget }
        set { promptsModel.promptBuilderTarget = newValue }
    }
    /// Live previews received during the current/last run (for the smoke test).
    @ObservationIgnored package var previewCount = 0

    // MARK: settings

    package var modelPath: String {
        didSet { if persistSettings { AppDefaults.shared.set(modelPath, forKey: "modelPath") } }
    }
    package var outputDirectory: String {
        didSet {
            if persistSettings { AppDefaults.shared.set(outputDirectory, forKey: "outputDirectory") }
            reloadHistory()
        }
    }
    /// False for offscreen snapshots: no settings writes, no model loading.
    @ObservationIgnored package let persistSettings: Bool
    @ObservationIgnored let autoloadModel: Bool

    /// `library` nil: the user's library (or a throwaway one when the app runs a smoke test or snapshot);
    /// `restoreSession` false starts with one new tab.
    package init(persistSettings: Bool = true, autoloadModel: Bool = true, library: LibraryPaths? = nil,
         restoreSession: Bool? = nil) {
        self.persistSettings = persistSettings
        self.autoloadModel = autoloadModel
        if !persistSettings || Self.isAutomatedRun { showHelper = false }
        connections = ConnectionStore(fileURL: persistSettings && !Self.isAutomatedRun ? ConnectionStore.defaultFileURL : nil,
                                      registry: RemoteNodes.makeRegistry())
        let defaults = AppDefaults.shared
        let path = defaults.string(forKey: "modelPath") ?? AppModel.guessModelPath()
        let out = defaults.string(forKey: "outputDirectory")
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/AIStudio")
        modelPath = path
        outputDirectory = out
        let lib = library ?? Self.launchLibrary()
        self.library = lib
        lib.ensure()
        InputFolder.url = lib.input
        workflowTree = WorkflowStore(root: lib.workflows).tree()
        let first = WorkflowDocument(name: "Untitled", graph: GraphTemplates.textToImage(modelPath: path, outputDirectory: out))
        tabs = [first]
        activeTabID = first.id
        if persistSettings {
            if let d = defaults.data(forKey: "promptStyles"), let s = try? JSONDecoder().decode([PromptStyle].self, from: d) {
                styles = s
            }
            if defaults.object(forKey: "memoryBudget") != nil { memoryBudget = defaults.double(forKey: "memoryBudget") }
        }
        chatsModel.host = self
        registerChatReplies()
        objects3D.host = self
        charactersModel.host = self
        moviesModel.host = self
        promptsModel.host = self
        _ = studio  // made with the model, as before (not on a view's first read)
        reloadPresets()
        reloadAssets()
        promptsModel.installPromptEngineHook()
        installMacCopyHook()
        if restoreSession ?? (persistSettings && !Self.isAutomatedRun) { restoreTabs() }
        chatsModel.restoreOpenChats()
        // Scheduled prompts and wake-ups saved in earlier sessions fire from launch (not only once a sheet is open).
        if persistSettings { chatsModel.startScheduler() }
        moviesModel.restoreOpenMovies()
        objects3D.restoreOpenObjects()
        // Nothing came back (no chats or movies, only a blank workflow): the welcome page instead of that blank graph.
        if persistSettings && !Self.isAutomatedRun { showWelcomeIfNothingOpen() }
        if persistSettings { startSessionAutosave() }
        reloadHistory()
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.activeMemory = Engine.activeMemory()
                let models = self.engine.loadedModelsSnapshot()
                if models != self.loadedModels { self.loadedModels = models }
            }
        }
    }

    /// "Make Mac Copy…" asks with a cost sheet first (the conversion runs on a paid CPU container); a GGUF model that
    /// needs no conversion costs nothing and just runs.
    private func installMacCopyHook() {
        chatsModel.llm.presentMacCopyOffer = { [weak self] offer in
            guard let self, offer.usd > 0 else { offer.run(); return }
            let line = CostEstimate.Line(label: "Convert to GGUF \(offer.quant)", count: 1, gpu: "CPU ×16",
                                         seconds: offer.minutes * 60, usd: offer.usd)
            let estimate = CostEstimate(title: offer.title, lines: [line], notes: offer.notes)
            self.pendingCostGate = CostGate(estimate: estimate, run: { offer.run() })
        }
    }

    /// The Qwen-Image folder: `qwen-turbo-mlx` in the models folder, else next to the working directory (older
    /// setups).
    static func guessModelPath() -> String {
        let candidates = [
            (AppDefaults.shared.string(forKey: "modelsDirectory").map { URL(fileURLWithPath: $0) } ?? ModelPaths.directory)
                .appendingPathComponent("qwen-turbo-mlx").path,
            FileManager.default.currentDirectoryPath + "/qwen-turbo-mlx",
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0 + "/model_index.json") } ?? candidates[0]
    }

    // MARK: schemas

    package func schema(for node: GraphNode) -> NodeSchema? {
        if node.type == Graph.subgraphType { return graph.subgraphSchema(node) }
        return registry.schema(node.type)
    }
    package var schemas: [NodeSchema] { registry.schemas }

    // MARK: undoable edits

    /// Replaces a tab's graph (the active one by default), registering the inverse with `undoManager`.
    package func setGraph(_ new: Graph, in doc: WorkflowDocument? = nil, actionName: String, undoManager: UndoManager?) {
        let doc = doc ?? active
        let old = doc.graph
        guard old != new else { return }
        doc.graph = new
        undoRevision &+= 1
        if doc === active {
            if !editingPath.isEmpty, levelGraph(editingPath) == nil { editingPath = []; selection = [] }
            selection = selection.filter { id in editorGraph.nodes.contains { $0.id == id } }
            if let g = selectedGroup, !(editorGraph.groups ?? []).contains(where: { $0.id == g }) { selectedGroup = nil }
        } else {
            doc.editingPath = []
            doc.selection = []
            doc.selectedGroup = nil
        }
        undoManager?.registerUndo(withTarget: doc) { [weak self] target in
            MainActor.assumeIsolated {
                self?.setGraph(old, in: target, actionName: actionName, undoManager: undoManager)
            }
        }
        undoManager?.setActionName(actionName)
    }

    package func mutate(_ actionName: String, undoManager: UndoManager?, _ body: (inout Graph) -> Void) {
        var g = graph
        body(&g)
        setGraph(g, actionName: actionName, undoManager: undoManager)
    }

    /// Records an edit whose live updates already happened (e.g. a drag) as one undo step.
    func commitLiveEdit(from start: Graph, in doc: WorkflowDocument? = nil, actionName: String, undoManager: UndoManager?) {
        let doc = doc ?? active
        let end = doc.graph
        doc.graph = start
        setGraph(end, in: doc, actionName: actionName, undoManager: undoManager)
    }

    // MARK: node helpers

    package func firstNode(ofType type: String) -> GraphNode? { graph.nodes.first { $0.type == type } }

    package func literal(_ nodeID: String, _ input: String) -> JSONValue? {
        guard let node = graph[nodeID] else { return nil }
        if case .value(let v)? = node.inputs[input] { return v }
        return schema(for: node)?.input(input)?.defaultValue
    }

    package func setLiteral(_ value: JSONValue, node: String, input: String, undoManager: UndoManager?) {
        guard literal(node, input) != value else { return }
        mutate("Change \(input)", undoManager: undoManager) { g in try? g.setValue(value, node: node, input: input) }
    }

    package func addNode(type: String, at point: GraphPoint, undoManager: UndoManager?) {
        guard let schema = registry.schema(type) else { return }
        var n = 1
        let base = type.lowercased()
        while editorGraph[n == 1 ? base : "\(base)\(n)"] != nil { n += 1 }
        let id = n == 1 ? base : "\(base)\(n)"
        var inputs: [String: NodeInput] = [:]
        for spec in schema.inputs where spec.type.isScalar {
            if let d = spec.defaultValue { inputs[spec.name] = .value(d) }
        }
        if type == "LoadModel" { inputs["path"] = .value(.string(modelPath)) }
        if type == "SaveImage" || type == "SaveModel3D" { inputs["directory"] = .value(.string(outputDirectory)) }
        // Auto-wire a MODEL input to the first model loader, the common case.
        if schema.inputs.contains(where: { $0.type == .model }),
           let m = editorGraph.nodes.first(where: { $0.type == "LoadModel" }) {
            inputs["model"] = .link(node: m.id, output: "model")
        }
        mutateEditor("Add \(schema.displayName)", undoManager: undoManager) { g in
            g.nodes.append(GraphNode(id: id, type: type, inputs: inputs, position: point))
        }
        selection = [id]
    }

    func deleteSelection(undoManager: UndoManager?) {
        let ids = selection
        guard !ids.isEmpty else { return }
        mutateEditor(ids.count == 1 ? "Delete Node" : "Delete Nodes", undoManager: undoManager) { g in
            g.nodes.removeAll { ids.contains($0.id) }
            for i in g.nodes.indices {
                for (name, input) in g.nodes[i].inputs {
                    if case .link(let src, _) = input, ids.contains(src) { g.nodes[i].inputs[name] = nil }
                }
            }
        }
        selection = []
    }

    func duplicateSelection(undoManager: UndoManager?) {
        guard let clip = clipboardForSelection() else { return }
        // Duplicates keep their inputs from nodes outside the selection.
        insert(NodeClipboard(nodes: clip.nodes, subgraphs: clip.subgraphs, origin: clip.origin),
               at: GraphPoint(x: clip.origin.x + 40, y: clip.origin.y + 40), keepExternalLinks: true,
               actionName: "Duplicate", undoManager: undoManager)
    }

    /// Validation error for the current graph, or nil when it can run.
    package var validationError: String? { validationError(of: graph) }

    package func validationError(of g: Graph) -> String? {
        do { _ = try GraphExecutor(registry: registry).validate(g); return nil }
        catch { return String(describing: error) }
    }

    func wouldCreateCycle(_ g: Graph) -> Bool {
        (try? GraphExecutor(registry: registry).topologicalOrder(g)) == nil
    }

    // MARK: queue

    var isRunning: Bool { queue.contains { if case .running = $0.status { return true } else { return false } } }
    var pendingCount: Int { queue.filter { $0.status == .pending }.count }

    /// Generate ▸ Queue Workflow (⌘↩), the toolbar's Generate and `queue.add`: the workflow in front, queued.
    @discardableResult
    package func enqueue(undoManager: UndoManager?) -> [UUID] { enqueue(doc: active) }

    /// Queues a tab's workflow `count` times (default: the batch count), with the toolbar's seed rule; the seeds used
    /// are written back to the tab's samplers. Returns the queued items (none when the graph doesn't validate: then
    /// `lastError` says why, unless `quiet`).
    @discardableResult
    package func enqueue(doc: WorkflowDocument, count: Int? = nil, quiet: Bool = false) -> [UUID] {
        if let err = doc.graph.nodes.isEmpty ? "Nothing to queue: the workflow has no nodes." : validationError(of: doc.graph) {
            if !quiet { lastError = err; NSSound.beep() }
            return []
        }
        if !quiet { lastError = nil }
        let samplers = doc.graph.nodes.filter {
            ["Sampler", "VideoSampler", "TextToAudio", "TextToMusic", "TextToSpeech"].contains($0.type)
                || RemoteNodes.types.contains($0.type)  // the Cloud GPU nodes all take a seed
        }.map(\.id)
        var ids: [UUID] = []
        for i in 0..<max(1, count ?? batchCount) {
            var g = doc.graph
            var seed: Int?
            if let s = samplers.first {
                let current: Int = {
                    guard let n = doc.graph[s] else { return 0 }
                    if case .value(.int(let v))? = n.inputs["seed"] { return v }
                    if case .int(let v)? = schema(for: n)?.input("seed")?.defaultValue { return v }
                    return 0
                }()
                let newSeed = randomizeSeed ? Int.random(in: 0...Int(Int32.max)) : current + i
                for id in samplers { try? g.setValue(.int(newSeed), node: id, input: "seed") }
                seed = newSeed
                if randomizeSeed || i > 0 {
                    // Reflect the seed actually used so the panel shows what produced the last image.
                    for id in samplers { try? doc.graph.setValue(.int(newSeed), node: id, input: "seed") }
                }
            }
            g = prepared(g, seed: seed ?? i, workflow: doc.name)
            let item = QueueItem(graph: g, title: title(for: g), seed: seed, docID: doc.id, workflow: doc.name,
                                 backendID: doc.backendID)
            ids.append(item.id)
            queue.append(item)
        }
        processQueue()
        return ids
    }

    /// Speaks a short sample in `voice` through the queue; the clip is shown and played, not saved to history.
    package func previewVoice(_ voice: String, speed: Double, modelPath: String) {
        let g = GraphTemplates.voicePreview(modelPath: modelPath, voice: voice, speed: speed)
        let name = SpeechVoices.all.first { $0.id == voice }?.label ?? voice
        queue.append(QueueItem(graph: g, title: "Voice preview: \(name)", seed: nil, docID: active.id, workflow: active.name))
        processQueue()
    }

    /// What titles a queue row: the prompt-like text of the first generating node, speech text included.
    package static let titleFields = promptFields.merging(["TextToSpeech": "text", "RemoteTextToSpeech": "text", "RemoteBreezeSpeech": "text"]) { a, _ in a }

    package func title(for g: Graph) -> String {
        // In the order of the graph, like the history's titles.
        for n in g.nodes {
            if let field = Self.titleFields[n.type], case .value(.string(let s))? = n.inputs[field], !s.isEmpty { return s }
        }
        return "Untitled graph"
    }

    /// The tab a queue item belongs to (the active one if that tab was closed).
    func document(for item: QueueItem) -> WorkflowDocument {
        tabs.first { $0.id == item.docID } ?? active
    }

    func document(id: UUID?) -> WorkflowDocument? { tabs.first { $0.id == id } }

    /// The backend a target id names (a removed or unusable connection falls back to this Mac).
    func backend(_ id: String) -> ExecutionBackend {
        if id != BackendID.local, let remote = connections.backend(id) { return remote }
        return localBackend
    }

    func backendName(_ id: String) -> String {
        id == BackendID.local ? "This Mac" : (connections.connection(id)?.name ?? "Removed server")
    }

    /// Starts the next pending item of every idle backend.
    func processQueue() {
        var busy = Set(runTasks.keys)
        for item in queue where item.status == .pending && !busy.contains(item.backendID) {
            busy.insert(item.backendID)
            start(item)
        }
    }

    private func start(_ item: QueueItem) {
        guard let idx = queue.firstIndex(where: { $0.id == item.id }) else { return }
        if item.backendID != BackendID.local && connections.backend(item.backendID) == nil {
            queue[idx].status = .failed("\(backendName(item.backendID)) has no URL or token; check it in Servers")
            return processQueue()
        }
        queue[idx].status = .running(step: 0, total: 0)
        let doc = document(for: item)
        runningDocID = doc.id
        doc.nodeStates = Dictionary(uniqueKeysWithValues: item.graph.nodes.map { ($0.id, NodeRunState.pending) })
        doc.nodeStatus = [:]
        doc.previewImage = nil
        doc.previewNode = nil
        let backend = backend(item.backendID)
        let coalescer = self.coalescer
        runTasks[item.backendID] = Task { [weak self] in
            guard let self else { return }
            do {
                let start = Date()
                let outputs = try await backend.run(item.graph, workflow: item.workflow) { event in
                    coalescer.push((item.id, event))
                }
                self.finish(item.id, status: .done(seconds: Date().timeIntervalSince(start)), outputs: outputs)
            } catch is CancellationError {
                self.finish(item.id, status: .cancelled, outputs: [])
            } catch {
                self.lastError = String(describing: error)
                self.finish(item.id, status: .failed(String(describing: error)), outputs: [])
            }
        }
    }

    private func handle(_ event: EngineEvent, item: UUID) {
        guard let qi = queue.first(where: { $0.id == item }) else { return }
        let doc = document(for: qi)
        switch event {
        case .started: break
        case .nodeStarted(let n): setState(.running(step: 0, total: 0), n, in: doc)
        case .nodeCached(let n): setState(.cached, n, in: doc)
        case .progress(let n, let step, let total, let preview):
            setState(.running(step: step, total: total), n, in: doc)
            if let preview { doc.previewImage = preview; doc.previewNode = n; previewCount += 1 }
            if let i = queue.firstIndex(where: { $0.id == item }) { queue[i].status = .running(step: step, total: total) }
        case .status(let n, let text):
            doc.nodeStatus[n] = text?.isEmpty == false ? text : nil
            if let i = queue.firstIndex(where: { $0.id == item }) { queue[i].statusText = doc.nodeStatus[n] }
        case .nodeFinished(let n, let s, let peak):
            // A node's last status stays until the next run (a remote node's "GPU 48 s · ≈ $0.05").
            setState(.done(seconds: s, peakMemory: peak), n, in: doc)
        case .nodeFailed(let n, let msg):
            setState(.failed(msg), n, in: doc)
            doc.nodeStatus[n] = nil
        case .finished, .cancelled: break
        }
    }

    private func finish(_ id: UUID, status: QueueItem.Status, outputs: [EngineOutput]) {
        // Let queued progress events land before marking the item finished.
        coalescer.drain()
        Task { @MainActor in
            if let i = queue.firstIndex(where: { $0.id == id }) { queue[i].status = status }
            let item = queue.first { $0.id == id }
            let doc = item.map(document(for:)) ?? active
            doc.record(outputs)
            // After the line above, so a finished plot's grid replaces the last cell's image.
            if let gid = item?.groupID, let cell = item?.cell {
                recordPlotCell(gid, cell: cell, image: outputs.last?.image)
            }
            doc.previewImage = nil
            doc.previewNode = nil
            if let backendID = item?.backendID { runTasks[backendID] = nil }
            runningDocID = queue.first { if case .running = $0.status { return true }; return false }?.docID
            if !outputs.isEmpty { reloadHistory() }
            processQueue()
        }
    }

    package func cancelCurrent() { runTasks.values.forEach { $0.cancel() } }

    func cancelAll() {
        for i in queue.indices where queue[i].status == .pending { queue[i].status = .cancelled }
        runTasks.values.forEach { $0.cancel() }
        completePlotsIfDone()
    }

    func removeFromQueue(_ id: UUID) {
        guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
        if case .running = queue[i].status { return }
        queue.remove(at: i)
        completePlotsIfDone()
    }

    func clearFinished() { queue.removeAll { $0.isFinished } }

    func movePending(from source: IndexSet, to destination: Int) { queue.move(fromOffsets: source, toOffset: destination) }

    // MARK: model

    /// Loads the image model at `modelPath` (Generate ▸ Load Model Now, `models.load`). At launch a model that isn't
    /// chosen or on disk (never downloaded, or deleted) is skipped quietly; asked for by hand, it says so.
    package func preloadModel(atLaunch: Bool = false) {
        guard !modelLoading else { return }
        if modelPath.isEmpty {
            modelStatus = "No model chosen"
            if !atLaunch { lastError = "No image model is chosen: pick one in the Models window" }
            return
        }
        let missing = !FileManager.default.fileExists(atPath: (modelPath as NSString).expandingTildeInPath)
        if missing {
            modelStatus = "Model not downloaded"
            if !atLaunch {
                lastError = "\(URL(fileURLWithPath: modelPath).lastPathComponent) isn't downloaded: get it in the Models window"
            }
            return
        }
        modelLoading = true
        modelStatus = "Loading model…"
        let path = modelPath
        Task {
            do {
                let name = try await engine.preload(modelPath: path)
                modelStatus = name
            } catch {
                modelStatus = "Model failed to load"
                lastError = String(describing: error)
            }
            modelLoading = false
        }
    }

    func unloadModel(_ key: String) {
        Task {
            await engine.unload(key)
            loadedModels = engine.loadedModelsSnapshot()
            if loadedModels.isEmpty { modelStatus = "Model not loaded" }
        }
    }

    /// Generate ▸ Unload Models and `models.unload`: every loaded image model freed; the task doing it.
    @discardableResult
    func unloadModels() -> Task<Void, Never> {
        Task {
            await engine.unloadModels()
            modelStatus = "Model not loaded"
            loadedModels = engine.loadedModelsSnapshot()
        }
    }

    /// Changes the Qwen-Image folder setting; Load Model nodes of the open tabs that used the old folder follow.
    func applyModelPath(_ path: String, undoManager: UndoManager?) {
        let old = modelPath
        modelPath = path
        for doc in tabs {
            var g = doc.graph
            for n in g.nodes where n.type == "LoadModel" {
                if case .value(.string(let p))? = n.inputs["path"], p == old {
                    try? g.setValue(.string(path), node: n.id, input: "path")
                }
            }
            setGraph(Self.syncingImg2Img(g), in: doc, actionName: "Change Model",
                     undoManager: doc === active ? undoManager : doc.undoManager)
        }
    }

    // MARK: history & files

    /// The output folder and its per-workflow subfolders (one level; not `masks`).
    package func reloadHistory() {
        let dir = URL(fileURLWithPath: (outputDirectory as NSString).expandingTildeInPath)
        let fm = FileManager.default
        let top = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                               options: [.skipsHiddenFiles])) ?? []
        var urls: [URL] = []
        for url in top {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                guard url.lastPathComponent != "masks" else { continue }
                urls += (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey],
                                                     options: [.skipsHiddenFiles])) ?? []
            } else {
                urls.append(url)
            }
        }
        history = urls.compactMap { url -> HistoryItem? in
            let ext = url.pathExtension.lowercased()
            let kind: MediaKind
            if ext == "png" { kind = .image }
            else if MediaIO.videoExtensions.contains(ext) { kind = .video }
            else if MediaIO.audioExtensions.contains(ext) { kind = .audio }
            else if ext == "glb" { kind = .model3d }
            else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let folder = url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL
                ? nil : url.deletingLastPathComponent().lastPathComponent
            return HistoryItem(url: url, date: date, kind: kind, prompt: promptCache[url],
                               isFavorite: Favorites.isFavorite(url), workflow: folder)
        }.sorted { $0.date > $1.date }
        loadHistoryPrompts()
    }

    package func show(_ item: HistoryItem) {
        if item.kind != .image {
            displayedMedia = (item.url, item.kind)
            displayedURL = item.url
            displayedImage = nil
            if item.kind == .video {
                let url = item.url
                Task { if displayedMediaURL == url { displayedImage = await MediaIO.posterFrame(url) } }
            }
            return
        }
        displayedMedia = nil
        if let src = CGImageSourceCreateWithURL(item.url as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            displayedImage = img
            displayedURL = item.url
        }
    }

    /// Graph embedded in a PNG saved by SaveImage, or in a GLB saved by SaveModel3D (its asset extras).
    package nonisolated static func embeddedGraph(in url: URL) -> Graph? {
        if url.pathExtension.lowercased() == "glb" {
            guard let json = GLBFile.extras(of: url)[GLBFile.graphKey] else { return nil }
            return try? JSONDecoder().decode(Graph.self, from: Data(json.utf8))
        }
        guard let json = StandardNodes.embeddedGraph(ImageArray.readPNGText(url)) else { return nil }
        return try? JSONDecoder().decode(Graph.self, from: Data(json.utf8))
    }

    func trash(_ item: HistoryItem) {
        try? FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
        if displayedURL == item.url { displayedImage = nil; displayedURL = nil; displayedMedia = nil }
        reloadHistory()
    }
}
