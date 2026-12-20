import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// What the Servers panel's Language Models tab and its two sheets show beyond the rows: the header, the hint, the
/// Add a Model sheet's fields and what its Look Up found, and an installed model's settings sheet. The app's bridge
/// keeps it in step with the chats' `LLMCatalog` (docs/metalgraphics-migration-plan.md, phase 5.3); the tree writes
/// the text fields and switches, and asks for everything else through the store.
@Model
public final class LanguageModelsModel {
    public static let shared = LanguageModelsModel()

    // The tab
    /// A GPU server (or This Mac's) is there to add a model to.
    public var canAdd: Bool = false
    /// No model and no install anywhere: the tab says how to add one.
    public var hint: Bool = false

    // Add a Model from a Link
    /// The servers to add to (shown when there are several), and the one chosen.
    public var addServers: [LLMChoice] = []
    public var addServerTitle: String = ""
    /// This Mac's server: a .gguf on disk can be chosen.
    public var addLocal: Bool = false
    public var addLink: String = ""
    public var addBusy: Bool = false
    public var addError: String = ""
    /// The chosen .gguf file and vision projector (This Mac), "" when none.
    public var addFile: String = ""
    public var addProjector: String = ""
    /// The Look Up found the model: its repo, a line of facts, the parsers, its notes, and why it fits nowhere.
    public var addFound: Bool = false
    public var addRepo: String = ""
    public var addFacts: String = ""
    public var addParsers: String = ""
    public var addNotes: String = ""
    public var addNoFit: String = ""
    /// The GGUF quantizations (shown when there are several), the GPU options that fit, the context steps.
    public var addQuants: [LLMChoice] = []
    public var addQuantTitle: String = ""
    public var addGPUs: [LLMChoice] = []
    public var addGPUTitle: String = ""
    public var addContexts: [LLMChoice] = []
    public var addContextTitle: String = ""
    public var addName: String = ""
    public var addID: String = ""
    public var addCanInstall: Bool = false

    // An installed model's GPUs, context and start-up
    public var setTitle: String = ""
    /// The plan came from the server (else a spinner, or the error).
    public var setLoaded: Bool = false
    public var setError: String = ""
    public var setBusy: Bool = false
    /// A re-plan for a new context is on its way.
    public var setReplanning: Bool = false
    public var setContexts: [LLMChoice] = []
    public var setContextTitle: String = ""
    public var setGPUs: [LLMChoice] = []
    public var setGPUTitle: String = ""
    /// A GPU server's model (This Mac's has no GPU to fall back from): the fallback list shows.
    public var setFallbacks: Bool = false
    public var setFallbackTitle: String = ""
    /// "Keep waiting for H100." while the list is empty, else "".
    public var setFallbackEmpty: String = ""
    /// The GPUs the list can take (an empty list says why none).
    public var setFallbackChoices: [LLMChoice] = []
    public var setFallbackHelp: String = ""
    /// "Smaller GPUs can't hold 256k of context.", the chosen GPU's note, "≈ 3 agents at once at this context".
    public var setSmaller: String = ""
    public var setNote: String = ""
    public var setAgents: String = ""
    public var setLoadFormats: [LLMChoice] = []
    public var setLoadFormatTitle: String = "Standard"
    /// GGUF and Edge0 models: their own engine reads the weights.
    public var setLoadFormatEnabled: Bool = true
    public var setLoadFormatHelp: String = ""
    public var setSnapshot: Bool = false
    public var setSnapshotEnabled: Bool = true
    public var setSnapshotHelp: String = ""
    /// The model has MTP layers: Faster replies shows.
    public var setHasMTP: Bool = false
    public var setMTP: Bool = true
    public var setMTPHelp: String = ""
    /// "Starts take about 1 min 44 s (typical of the last 4)." and the last start's breakdown, "" when never started.
    public var setColdStart: String = ""
    public var setLastStart: String = ""
    /// It runs: the change applies after a restart (Save and Restart shows).
    public var setRunning: Bool = false

    public init() {}
}

/// One option of a sheet's menus: its id, its title, and whether it is the one chosen.
public struct LLMChoice: Equatable, Sendable {
    public var id: String
    public var title: String
    public var checked: Bool
    public init(id: String, title: String, checked: Bool = false) {
        self.id = id
        self.title = title
        self.checked = checked
    }
}

/// One row of the tab: a server's error ("error:"), an install in progress ("install:"), a model ("model:") or a Mac
/// copy in progress ("macCopy:").
@Model
public final class LLMRowItem {
    public var id: String = ""
    /// "error", "install", "model" or "macCopy".
    public var kind: String = "model"
    public var title: String = ""
    /// A model's facts ("H100 · 128k context · vision"); an install's or a copy's state ("12 of 60 GB", "Failed").
    public var detail: String = ""
    /// An install's or a copy's progress, 0 to 1; below 0 when it has none.
    public var progress: Float = -1
    /// Its error, "" when none (an install's or a copy's).
    public var error: String = ""
    public var failed: Bool = false

    // A model
    /// A Claude model: on the subscription, no GPU, nothing to start, configure or remove.
    public var subscription: Bool = false
    /// "Removing…": an action with no engine state of its own, shown instead of the chip.
    public var busy: String = ""
    /// The engine chip: its state ("cold", "starting", "loading", "ready", "stopping", "failed"), words and tooltip,
    /// and the loading progress (below 0 when none).
    public var chipState: String = "cold"
    public var chipLabel: String = ""
    public var chipHelp: String = ""
    public var chipProgress: Float = -1
    /// The last action that failed, with × to dismiss it.
    public var failure: String = ""
    public var help: String = ""
    /// Its menu: Start, Shut Down GPU, Cancel the Start (or what runs, greyed out), the settings, Make Mac Copy…,
    /// Remove….
    public var powerTitle: String = "Start"
    public var powerEnabled: Bool = true
    public var settingsTitle: String = "GPUs and Context…"
    public var idle: Bool = true
    public var macCopyShown: Bool = false
    public var macCopyEnabled: Bool = true

    // A Mac copy
    public var finished: Bool = false

    /// Its frame and its failure's in the window (x, y, width, height): the `mac-copy-row` and `llm-action-error`
    /// anchors.
    public var frame: SIMD4<Float> = .zero
    public var failureFrame: SIMD4<Float> = .zero

    public init(id: String) { self.id = id }
}

/// One GPU of the settings sheet's fallback list, tried in order when the chosen one doesn't come.
@Model
public final class LLMFallbackItem {
    public var id: String = ""
    public var index: Int = 0
    /// "1. Try H200"
    public var title: String = ""
    public var price: String = ""
    /// "too small for 256k", "" when it fits.
    public var warning: String = ""
    /// "no fast start or snapshot there", "" otherwise.
    public var note: String = ""

    public init(id: String) { self.id = id }
}

/// What the tab and its sheets ask main to do; rows are named by their id.
public enum LanguageModelsAction: Equatable, Sendable {
    /// The header's +: Add a Model from a Link.
    case add
    /// A click on a model's row: a chat with it (the open one, else a new one); its menu's New Chat.
    case chat(String)
    case newChat(String)
    /// The menu's Start, or Shut Down GPU / Cancel the Start.
    case power(String)
    case settings(String)
    case macCopy(String)
    /// Asks first (an alert), then removes the model from its server.
    case remove(String)
    case dismissFailure(String)
    case cancelCopy(String)
    case retryCopy(String)

    // Add a Model
    case addServer(String)
    case lookUp
    case quant(String)
    case gpu(Int)
    case context(Int)
    case chooseFile
    case chooseProjector
    case removeProjector
    case install

    // The settings sheet
    case setContext(Int)
    case setGPU(Int)
    case loadFormat(String)
    case addFallback(Int)
    case fallbackUp(Int)
    case removeFallback(Int)
    case save(restart: Bool)

    /// Cancel: the sheet closes.
    case close
}

/// The tab's rows, the settings sheet's fallback list, and the way back to main. Thread-safe: the tree reads it on
/// its own thread.
public final class LanguageModelsStore: @unchecked Sendable {
    public static let shared = LanguageModelsStore()

    public let model: LanguageModelsModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: LLMRowItem] = [:]
    private var fallbackIDs: [String] = []
    private var fallbacks: [String: LLMFallbackItem] = [:]
    private let observers = ModelObservers()
    private let fallbackObservers = ModelObservers()
    private var perform: @MainActor @Sendable (LanguageModelsAction) -> Void = { _ in }

    public init(model: LanguageModelsModel = .shared) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }
    public var fallbackChanges: ModelObservers { self.fallbackObservers }

    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> LLMRowItem? { self.lock.withLock { self.items[id] } }
    public var allItems: [LLMRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order; an item no row holds any more is dropped.
    public func setRows(_ new: [LLMRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public var fallbackRows: [ModelsRowID] { self.lock.withLock { self.fallbackIDs.map(ModelsRowID.init) } }
    public func fallback(_ id: String) -> LLMFallbackItem? { self.lock.withLock { self.fallbacks[id] } }
    public var allFallbacks: [LLMFallbackItem] { self.lock.withLock { self.fallbackIDs.compactMap { self.fallbacks[$0] } } }

    public func setFallbacks(_ new: [LLMFallbackItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.fallbacks = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.fallbackIDs != ids
            self.fallbackIDs = ids
            return changed
        }
        if changed { self.fallbackObservers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (LanguageModelsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: LanguageModelsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
