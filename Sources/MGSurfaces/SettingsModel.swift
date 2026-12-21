import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the Settings window's General tab shows and edits (docs/metalgraphics-migration-plan.md, phase 3): a
/// `@Model`, so the tree on its window thread binds it, and the app's bridge on main mirrors `AppDefaults`,
/// `AppModel` and `LocalServer` into it and applies the tree's edits back (the plan's state bridge, §1). Each value
/// is a plain copy; the app owns the truth.
@Model
public final class SettingsModel {
    public static let shared = SettingsModel()

    // Appearance: "system", "light" or "dark" (`MGAppearance`).
    public var appearance: String = "system"

    // Library and folders. `libraryNext` is a folder chosen for the next launch, "" when none.
    public var libraryPath: String = ""
    public var libraryNext: String = ""
    public var modelPath: String = ""
    public var outputDirectory: String = ""

    // Graph editor: `wireStyle` is "rightAngle", "curved" or "straight" (`WireStyle`).
    public var wireStyle: String = "rightAngle"
    public var showModelWires: Bool = false
    public var snapToGrid: Bool = true
    public var showMinimap: Bool = true
    /// The chats are drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.4), not SwiftUI.
    public var metalGraphicsChat: Bool = false

    // Memory: the share of RAM models may use, and the RAM, in GB.
    public var memoryBudget: Double = 0.8
    public var memoryTotalGB: Double = 0

    // Claude: the CLI's path ("" when not installed), its version, whether it is too old, and the token.
    public var claudePath: String = ""
    public var claudeVersion: String = ""
    public var claudeOutdated: Bool = false
    public var claudeTokenSaved: Bool = false
    /// What is typed in the token field; Save sends it, and the app clears it.
    public var claudeTokenDraft: String = ""

    // This Mac: the local server ("stopped", "starting", "running", "failed") and what it needs.
    public var serverState: String = "stopped"
    public var serverStatus: String = "Stopped"
    public var serverAvailable: Bool = false
    public var serverLogExists: Bool = false
    public var uvPath: String = ""
    public var llamaCommit: String = ""
    public var llamaScriptBundled: Bool = false
    public var macMemory: String = "—"
    public var modelsFolder: String = ""

    // Prompt assistant: each system prompt, "" for the built-in one, and the built-in ones.
    public var enhancePrompt: String = ""
    public var editPrompt: String = ""
    public var describePrompt: String = ""
    public var enhanceDefault: String = ""
    public var editDefault: String = ""
    public var describeDefault: String = ""

    public init() {}

    /// What "Models may use" shows: the budget in GB.
    public func memoryText(budget: Double, total: Double) -> String {
        "\(Int((total * budget).rounded())) GB"
    }
}

/// One prompt style as the General tab edits it: its own `@Model`, so its row binds the name and template and the
/// bridge hears each edit.
@Model
public final class PromptStyleItem {
    public var name: String = ""
    public var template: String = ""

    public init(name: String, template: String) {
        self.name = name
        self.template = template
    }
}

/// A row of the styles list: the style at `index`, under the generation of the list it was made for, so a restore
/// (new items under the same indices) makes new rows.
public struct PromptStyleRowID: Identifiable, Equatable, Sendable {
    public let generation: Int
    public let index: Int
    public var id: String { "\(self.generation).\(self.index)" }

    public init(generation: Int, index: Int) {
        self.generation = generation
        self.index = index
    }
}

/// What the General tab asks the app to do on main: what its buttons do that is not a value (a folder panel, Finder,
/// Terminal, the server).
public enum SettingsAction: String, CaseIterable, Sendable {
    case showLibrary, changeLibrary, chooseModelFolder, chooseOutputFolder
    case checkClaude, updateClaude, getClaude, saveClaudeToken, removeClaudeToken, getClaudeToken
    case startServer, stopServer, restartServer, showServerLog, getUV, buildLlama, recheckServer, showModelsFolder
    case addStyle, restoreStyles, openWildcards
}

/// The General tab's store: the model, the prompt styles' items (a list over a model's array is a `@State` mirror,
/// subscribed by hand: `changes`), and the way back to main for actions.
public final class SettingsStore: @unchecked Sendable {
    public static let shared = SettingsStore()

    public let model: SettingsModel
    /// Notified when the style items change (not when one is edited: its row reads it).
    public let changes = ModelObservers()
    private let lock = NSLock()
    private var storedStyles: [PromptStyleItem] = []
    private var storedGeneration = 0
    private var perform: @MainActor @Sendable (SettingsAction) -> Void = { _ in }
    private var remove: @MainActor @Sendable (Int) -> Void = { _ in }

    public init(model: SettingsModel = .shared) {
        self.model = model
    }

    public var styles: [PromptStyleItem] { self.lock.withLock { self.storedStyles } }
    /// Advanced by every new set of items.
    public var generation: Int { self.lock.withLock { self.storedGeneration } }

    /// The rows for the items now.
    public var rows: [PromptStyleRowID] {
        self.lock.withLock {
            self.storedStyles.indices.map { PromptStyleRowID(generation: self.storedGeneration, index: $0) }
        }
    }

    public func item(at index: Int) -> PromptStyleItem? {
        self.lock.withLock { self.storedStyles.indices.contains(index) ? self.storedStyles[index] : nil }
    }

    /// From the app's bridge, on main: a new set of items.
    public func setStyles(_ styles: [PromptStyleItem]) {
        self.lock.withLock {
            self.storedStyles = styles
            self.storedGeneration += 1
        }
        self.changes.notify()
    }

    public func setActions(
        perform: @escaping @MainActor @Sendable (SettingsAction) -> Void,
        removeStyle: @escaping @MainActor @Sendable (Int) -> Void
    ) {
        self.lock.withLock {
            self.perform = perform
            self.remove = removeStyle
        }
    }

    /// From a tree, on its window thread: runs on main.
    public func request(_ action: SettingsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    public func requestRemoveStyle(at index: Int) {
        let remove = self.lock.withLock { self.remove }
        DispatchQueue.main.async { remove(index) }
    }
}
