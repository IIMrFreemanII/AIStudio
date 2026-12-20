import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// What the sidebar's Sessions panel shows beyond its rows: the search, the New session button's project and the
/// rename sheet. The app's bridge keeps it in step with the chats (docs/metalgraphics-migration-plan.md, phase 5.3).
@Model
public final class SessionsModel {
    public static let shared = SessionsModel()

    public var query: String = ""
    /// No session at all: the panel says where sessions come from.
    public var empty: Bool = true
    /// The search found nothing ("No sessions match “x”."), else "".
    public var noMatches: String = ""
    /// Where New session starts one (a project's name), "" when it asks for a folder.
    public var newProject: String = ""
    public var newHelp: String = "New coding session in a project folder (⇧⌥⌘N)"

    // Rename
    public var renameShown: Bool = false
    public var renameDraft: String = ""

    /// New session's frame in the window (x, y, width, height): the Studio agent's `new-session` anchor.
    public var newFrame: SIMD4<Float> = .zero

    public init() {}
}

/// One row: a group's header ("group:" and its key) or a session ("session:" and its id).
@Model
public final class SessionRowItem {
    public var id: String = ""
    /// "group" or "session".
    public var kind: String = "session"
    public var title: String = ""
    /// A group's or an idle session's SF Symbol.
    public var icon: String = "bubble.left"

    // A group
    public var count: Int = 0
    public var open: Bool = true
    /// A session in it is working or waiting (shown while folded).
    public var working: Bool = false
    /// A project's group: its + starts a session there.
    public var canNew: Bool = false

    // A session
    /// "working", "waiting", "unread", "failed" or "idle".
    public var status: String = "idle"
    /// The chat in front.
    public var active: Bool = false
    public var pinned: Bool = false
    public var archived: Bool = false
    /// Nested under its parent (0, 1, 2).
    public var depth: Int = 0
    /// What the transcript search found, "" otherwise.
    public var snippet: String = ""
    /// The to-dos while it works ("3/5"), "" otherwise.
    public var todos: String = ""
    public var branch: Bool = false
    /// How long ago it was active ("5m", "Nov 3"), "" for one not saved yet.
    public var ago: String = ""
    /// The tooltip: the title, the model, the branch, the to-dos and the date.
    public var help: String = ""
    /// Working or waiting: the menu has Stop.
    public var stoppable: Bool = false
    /// Its frame in the window (x, y, width, height): the Studio agent's `session-row:` and `session-group:` anchors.
    public var frame: SIMD4<Float> = .zero

    public init(id: String) { self.id = id }
}

/// What the panel asks main to do; sessions are named by their id.
public enum SessionsAction: Equatable, Sendable {
    /// New session: in the project of the chat in front (or the latest), else a folder is chosen.
    case newSession
    case newSessionIn(String)
    case chooseFolder
    case newChat
    case newCharacterChat
    case newPromptChat
    case toggleGroup(String)
    /// A group's +: a new session in its project.
    case newInGroup(String)
    case open(UUID)
    case rename(UUID)
    case confirmRename
    case setPinned(UUID, Bool)
    case setArchived(UUID, Bool)
    case fork(UUID)
    case stop(UUID)
    case revealWorktree(UUID)
    case mergeBranch(UUID)
    case createPullRequest(UUID)
    case removeWorktree(UUID)
    /// Asks first (an alert), then moves the session to the Trash.
    case delete(UUID)
}

/// The panel's rows and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class SessionsStore: @unchecked Sendable {
    public static let shared = SessionsStore()

    public let model: SessionsModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: SessionRowItem] = [:]
    private var recents: [(String, String)] = []
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (SessionsAction) -> Void = { _ in }

    public init(model: SessionsModel = .shared) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }

    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }

    public func item(_ id: String) -> SessionRowItem? { self.lock.withLock { self.items[id] } }

    public var allItems: [SessionRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order; an item no row holds any more is dropped.
    public func setRows(_ new: [SessionRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    /// The recent projects New session's menu offers: (name, path).
    public var recentProjects: [(name: String, path: String)] { self.lock.withLock { self.recents.map { ($0.0, $0.1) } } }

    public func setRecentProjects(_ projects: [(String, String)]) {
        self.lock.withLock { self.recents = projects }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (SessionsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: SessionsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// SF Symbols as the chat surfaces draw them: templates the role tints, made once per name and size.
public enum ChatIcons {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSImage] = [:]

    public static func symbol(_ name: String, size: CGFloat = 11, weight: NSFont.Weight = .regular) -> NSImage {
        let key = "\(name)@\(size)@\(weight.rawValue)"
        return self.lock.withLock {
            if let image = self.cache[key] { return image }
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
            image.isTemplate = true
            self.cache[key] = image
            return image
        }
    }
}
