import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// What one chat's surface shows beyond its rows: the header, the banners, the empty state, the composer, and what the
/// transcript is asked to do. The app's bridge writes it on main from the chat (docs/metalgraphics-migration-plan.md,
/// phase 5.4); the surface reads it on the window's thread.
@Model
public final class ChatSurfaceModel {
    public let id: String
    public var title: String = ""
    /// "chat", "coding", "helper", "prompt", "character", "studio" or "object".
    public var kind: String = "chat"
    public var header: ChatHeaderData = ChatHeaderData()
    public var banners: ChatBannerData = ChatBannerData()
    public var empty: ChatEmptyData = ChatEmptyData()
    public var composer: ChatComposerData = ChatComposerData()
    public var request: ChatTranscriptRequest = ChatTranscriptRequest()
    /// A coding chat: its side panel (`CodingSideColumn`, its rail and its panes) beside the conversation.
    public var sideShown: Bool = false
    /// A coding chat's editor takes the conversation's column (Expand).
    public var editorExpanded: Bool = false
    /// The app's bar under the header (a prompt chat's run card) and its card above the composer (a cost gate).
    public var hasBar: Bool = false
    public var hasGate: Bool = false
    /// Which of the app's parts (`ChatSurfaceStore.setPart`) the bar and the card are: "bar" and "gate", or a feature's
    /// own (the Studio agent's plan and gate bar).
    public var barPart: String = "bar"
    public var gatePart: String = "gate"
    /// Whether the user is at the bottom of the transcript (it follows a streaming reply then).
    public var pinned: Bool = true

    public init(id: String) { self.id = id }
}

/// One row of a chat's transcript.
@Model
public final class ChatRowItem: Identifiable {
    public let id: String
    public var data: ChatRowData = ChatRowData()

    public init(id: String) { self.id = id }
}

/// Which chats a place in the window shows (the Centre keeps a few built, hidden, so a switch is instant; the Graph
/// Helper's column shows one).
@Model
public final class ChatSlotModel {
    /// The chat in front ("" for none).
    public var front: String = ""
    /// The chats kept built (the front one among them), most recent first.
    public var kept: [String] = []
    /// The column's title row (the Graph Helper's, the prompt dock's): its symbol, title and buttons; "" for none.
    public var title: String = ""
    public var symbol: String = ""
    public var buttons: [ChatButtonSpec] = []

    public init() {}
}

/// The full-window media viewer over the chats: the items and the one shown.
@Model
public final class ChatViewerModel {
    public var shown: Bool = false
    public var items: [ChatMediaItem] = []
    public var index: Int = 0
    /// The file's buttons (Make 3D, Open as 3D Object, Upscale to 4K, Go to Source) and an upscale's status.
    public var buttons: [ChatButtonSpec] = []
    public var status: String = ""
    /// A file that isn't media: text or code in the read-only code editor (the "viewer" chat's code "preview"), a
    /// Markdown file rendered, or a PDF or anything else in a native view (its host "preview").
    public var preview: ChatViewerPreview = ChatViewerPreview()

    public init() {}
}

/// What the viewer shows a file in: `kind` is code, markdown, native or "" (still reading).
public struct ChatViewerPreview: Equatable, Sendable {
    public var kind: String = ""
    public var markdown: String = ""
    /// Moves when the preview changed, the same kind showing another file.
    public var revision: Int = 0
    public init() {}
}

/// What a chat surface asks main to do. Chats are named by their id.
public enum ChatAction: Equatable, Sendable {
    /// A button or menu item the bridge named.
    case invoke(String, String)
    /// The composer's text changed.
    case draft(String, String)
    case send(String)
    case stop(String)
    /// `ask_user`'s answers, one per question (nil: skipped), for the call.
    case answer(String, String, [ChoiceAnswer?])
    /// The plan's Keep Planning, with the note.
    case keepPlanning(String, String)
    /// A user message edited in place and sent again: the chat, the turn, the text.
    case resend(String, String, String)
    /// Files dropped on the chat.
    case drop(String, [URL])
    /// A field's text as typed (a coding chat's side panel: the file filter, the commit message, the address; the
    /// chat's sheets): the chat, the field's name, the text.
    case field(String, String, String)
    /// The viewer's arrows, and its close.
    case viewerStep(Int)
    case viewerClose
}

/// One chat's surface state: its model, its rows, and the AppKit views it holds. Thread-safe.
public final class ChatSurfaceChat: @unchecked Sendable {
    public let id: String
    public let model: ChatSurfaceModel
    /// A coding chat's side panel.
    public let side = CodingSideModel()
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: ChatRowItem] = [:]
    private let observers = ModelObservers()
    private var hosts: [String: NativeViewHost] = [:]
    private var codes: [String: SideCodeSync] = [:]

    public init(id: String) {
        self.id = id
        self.model = ChatSurfaceModel(id: id)
    }

    public var changes: ModelObservers { self.observers }
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public var rowIDs: [String] { self.lock.withLock { self.ids } }
    public func item(_ id: String) -> ChatRowItem? { self.lock.withLock { self.items[id] } }
    public var allItems: [ChatRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order: their items are kept by id, so a row whose data changed is updated, not rebuilt.
    public func setRows(_ new: [ChatRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    /// An AppKit view the chat holds (its side panel, its expanded editor, a widget by call id), kept as chats switch.
    public func host(_ name: String) -> NativeViewHost? { self.lock.withLock { self.hosts[name] } }

    public func setHost(_ name: String, _ host: NativeViewHost?) {
        self.lock.withLock { self.hosts[name] = host }
    }

    /// A file's text in the code editor, between main's buffer and the window's document, by the editor's host name
    /// ("code:<path>"), kept as chats switch.
    public func code(_ name: String) -> SideCodeSync? { self.lock.withLock { self.codes[name] } }

    public func setCode(_ name: String, _ sync: SideCodeSync?) {
        self.lock.withLock { self.codes[name] = sync }
    }
}

/// Every chat surface's state, the places that show them, and the way back to main. Thread-safe: the trees read it on
/// their threads.
public final class ChatSurfaceStore: @unchecked Sendable {
    public static let shared = ChatSurfaceStore()

    /// The main window's Centre (several kept) and the Graph Helper's column (one, compact).
    public let centre = ChatSlotModel()
    public let helper = ChatSlotModel()
    public let viewer = ChatViewerModel()
    private let lock = NSLock()
    private var chats: [String: ChatSurfaceChat] = [:]
    private var perform: @MainActor @Sendable (ChatAction) -> Void = { _ in }
    private var bars: [String: @Sendable (String) -> UIElement?] = [:]
    /// Frames of named controls (the Studio agent's and smoke checks' anchors), by name, by chat: window points.
    private var frames: [String: [String: SIMD4<Float>]] = [:]
    private var onNewAnchor: @Sendable (String) -> Void = { _ in }

    public init() {}

    /// The chat's state, made the first time it is asked for.
    public func chat(_ id: String) -> ChatSurfaceChat {
        self.lock.withLock {
            if let chat = self.chats[id] { return chat }
            let chat = ChatSurfaceChat(id: id)
            self.chats[id] = chat
            return chat
        }
    }

    public func existing(_ id: String) -> ChatSurfaceChat? { self.lock.withLock { self.chats[id] } }
    public var chatIDs: [String] { self.lock.withLock { Array(self.chats.keys) } }

    /// Forgets a chat no place shows any more.
    public func drop(_ id: String) {
        self.lock.withLock {
            self.chats[id] = nil
            for name in self.frames.keys { self.frames[name]?[id] = nil }
        }
    }

    // MARK: The app's parts

    /// Registers what the app draws in a chat (MGStudios' prompt run card as "bar", a cost gate as "gate"): made in
    /// the chat's tree for its id, nil for none.
    public func setPart(_ name: String, _ make: @escaping @Sendable (String) -> UIElement?) {
        self.lock.withLock { self.bars[name] = make }
    }

    public func makePart(_ name: String, chat: String) -> UIElement? {
        let make = self.lock.withLock { self.bars[name] }
        return make?(chat)
    }

    // MARK: Anchors

    public func setAnchor(_ name: String, chat: String, frame: SIMD4<Float>) {
        let new: Bool = self.lock.withLock {
            let new = self.frames[name] == nil
            self.frames[name, default: [:]][chat] = frame
            return new
        }
        if new {
            let told = self.lock.withLock { self.onNewAnchor }
            told(name)
        }
    }

    public func removeAnchor(_ name: String, chat: String) {
        self.lock.withLock { self.frames[name]?[chat] = nil }
    }

    /// The frame of a named control in the chat shown in `chats` order (the Centre's front chat, then the helper's).
    public func anchorFrame(_ name: String, in chats: [String]) -> SIMD4<Float>? {
        self.lock.withLock {
            guard let byChat = self.frames[name] else { return nil }
            for chat in chats { if let f = byChat[chat], f.z > 0, f.w > 0 { return f } }
            return nil
        }
    }

    /// The same, with the chat it is in.
    public func anchor(_ name: String, in chats: [String]) -> (chat: String, frame: SIMD4<Float>)? {
        self.lock.withLock {
            guard let byChat = self.frames[name] else { return nil }
            for chat in chats { if let f = byChat[chat], f.z > 0, f.w > 0 { return (chat, f) } }
            return nil
        }
    }

    public var anchorNames: [String] { self.lock.withLock { Array(self.frames.keys) } }

    /// Told on main… or any thread: the bridge registers a name it has not seen.
    public func setAnchorObserver(_ told: @escaping @Sendable (String) -> Void) {
        self.lock.withLock { self.onNewAnchor = told }
    }

    // MARK: Back to main

    public func setActions(perform: @escaping @MainActor @Sendable (ChatAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: ChatAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
