import Foundation
import MetalGraphicsLib

// What a chat surface shows, as plain values the app's bridge fills from the chat on main
// (docs/metalgraphics-migration-plan.md, phase 5.4). Menus and buttons carry an action name; the tree asks main to run
// it (`ChatAction.invoke`), and the bridge keeps what each name does.

/// One line of a menu: an item that runs an action, a section's header, a separator, or a submenu.
public struct ChatMenuEntry: Equatable, Sendable {
    public enum Kind: Sendable, Equatable { case item, header, separator, submenu }
    public var kind: Kind
    public var title: String
    public var checked: Bool
    public var enabled: Bool
    public var destructive: Bool
    /// What choosing it asks main to do (`ChatAction.invoke`).
    public var action: String
    public var children: [ChatMenuEntry]

    public init(kind: Kind = .item, title: String = "", checked: Bool = false, enabled: Bool = true, destructive: Bool = false,
                action: String = "", children: [ChatMenuEntry] = []) {
        self.kind = kind
        self.title = title
        self.checked = checked
        self.enabled = enabled
        self.destructive = destructive
        self.action = action
        self.children = children
    }

    public static func item(_ title: String, _ action: String, checked: Bool = false, enabled: Bool = true) -> ChatMenuEntry {
        ChatMenuEntry(kind: .item, title: title, checked: checked, enabled: enabled, action: action)
    }

    public static func header(_ title: String) -> ChatMenuEntry { ChatMenuEntry(kind: .header, title: title, enabled: false) }
    public static var separator: ChatMenuEntry { ChatMenuEntry(kind: .separator) }
}

/// A button the surface draws: its title (or an SF Symbol alone), tooltip, look and action.
public struct ChatButtonSpec: Equatable, Sendable {
    public enum Style: Sendable, Equatable { case prominent, bordered, borderless, icon }
    public var title: String
    /// An SF Symbol: beside the title, or alone (`.icon`, with `title` as its label).
    public var symbol: String
    public var help: String
    public var style: Style
    public var enabled: Bool
    public var action: String
    /// The Studio agent's and the smoke checks' name for it ("" for none).
    public var anchor: String

    public init(_ title: String, action: String, symbol: String = "", help: String = "", style: Style = .bordered,
                enabled: Bool = true, anchor: String = "") {
        self.title = title
        self.symbol = symbol
        self.help = help
        self.style = style
        self.enabled = enabled
        self.action = action
        self.anchor = anchor
    }
}

/// An item of the header after the model: a menu (a character, a scene, a branch), a button, or a line of text.
public struct ChatHeaderItem: Equatable, Sendable {
    public var id: String
    public var title: String
    public var symbol: String
    public var help: String
    /// Not empty: a menu of these.
    public var menu: [ChatMenuEntry]
    /// With no menu, a button that runs this; "" for text.
    public var action: String
    public var anchor: String

    public init(id: String, title: String, symbol: String = "", help: String = "", menu: [ChatMenuEntry] = [],
                action: String = "", anchor: String = "") {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.help = help
        self.menu = menu
        self.action = action
        self.anchor = anchor
    }
}

/// A line of warning or note (above the composer, under the header).
public struct ChatNotice: Equatable, Sendable {
    public enum Tone: Sendable, Equatable { case warning, secondary, accent, destructive }
    public var text: String
    public var symbol: String
    public var tone: Tone
    public var help: String

    public init(_ text: String, symbol: String = "exclamationmark.triangle", tone: Tone = .warning, help: String = "") {
        self.text = text
        self.symbol = symbol
        self.tone = tone
        self.help = help
    }
}

/// A picture, a video, a 3D model or a file attached to a message or made by a tool.
public struct ChatAttachmentSpec: Equatable, Sendable {
    public enum Kind: Sendable, Equatable { case image, video, file, model3D }
    public var name: String
    /// The file on disk (a video's poster for its thumbnail).
    public var path: String
    public var thumbnail: String
    public var kind: Kind
    public var help: String
    /// What a click asks (the viewer); "" for nothing.
    public var action: String
    /// The ✕ of a pending attachment; "" for none.
    public var remove: String
    /// A character chat's video: "Have <name> Do This" (copies its moves); "" for none.
    public var copyMoves: String
    public var copyMovesTitle: String

    public init(name: String, path: String, thumbnail: String = "", kind: Kind, help: String = "", action: String = "",
                remove: String = "", copyMoves: String = "", copyMovesTitle: String = "") {
        self.name = name
        self.path = path
        self.thumbnail = thumbnail.isEmpty ? path : thumbnail
        self.kind = kind
        self.help = help
        self.action = action
        self.remove = remove
        self.copyMoves = copyMoves
        self.copyMovesTitle = copyMovesTitle
    }
}

/// A suggestion above the composer: a skill for "/", a project file for "@".
public struct ChatSuggestionSpec: Equatable, Sendable {
    public var label: String
    public var detail: String
    /// The draft once it is chosen.
    public var draft: String
    /// A file's path (its icon), "" for a skill.
    public var file: String

    public init(label: String, detail: String, draft: String, file: String = "") {
        self.label = label
        self.detail = detail
        self.draft = draft
        self.file = file
    }
}

/// A row of a bar above the composer (a character's media waiting for the user's OK): its text and buttons.
public struct ChatBarRow: Equatable, Sendable {
    public var id: String
    public var text: String
    public var buttons: [ChatButtonSpec]

    public init(id: String, text: String, buttons: [ChatButtonSpec]) {
        self.id = id
        self.text = text
        self.buttons = buttons
    }
}

/// A card above the composer (rewind, a macOS permission the tools lack): a title, lines, and buttons.
public struct ChatCardSpec: Equatable, Sendable {
    public var title: String
    public var lines: [String]
    /// Lines in the monospaced face (file paths).
    public var mono: [String]
    public var note: String
    public var buttons: [ChatButtonSpec]
    public var anchor: String

    public init(title: String, lines: [String] = [], mono: [String] = [], note: String = "", buttons: [ChatButtonSpec] = [],
                anchor: String = "") {
        self.title = title
        self.lines = lines
        self.mono = mono
        self.note = note
        self.buttons = buttons
        self.anchor = anchor
    }
}

/// One part of the context, in the ring's popover.
public struct ChatContextPart: Equatable, Sendable {
    public var name: String
    public var tokens: String
    public var share: Float
    public var hue: ThemeHue

    public init(name: String, tokens: String, share: Float, hue: ThemeHue) {
        self.name = name
        self.tokens = tokens
        self.share = share
        self.hue = hue
    }
}

/// The header: the model (its menu, the engine's state), the feature's items, and the chat's cost.
public struct ChatHeaderData: Equatable, Sendable {
    public var modelTitle: String = "Choose a model"
    /// The engine's state in its words ("Ready · $1.10/h"), "" for none.
    public var engine: String = ""
    /// "cold", "starting", "loading", "ready", "failed"…: the dot's colour.
    public var engineState: String = ""
    public var modelHelp: String = "The model this chat talks to"
    public var modelMenu: [ChatMenuEntry] = []
    public var items: [ChatHeaderItem] = []
    public var cost: String = ""
    public var costHelp: String = ""

    public init() {}
}

/// The lines between the header and the transcript.
public struct ChatBannerData: Equatable, Sendable {
    /// Bypass Permissions is on: what that means here, "" otherwise.
    public var bypass: String = ""
    /// A graph helper reply changed the workflow: "2 changes to Workflow", its tooltip, and Undo's action.
    public var undo: String = ""
    public var undoHelp: String = ""
    public var undoAction: String = ""

    public init() {}
}

/// What shows instead of the transcript while the chat has no messages.
public struct ChatEmptyData: Equatable, Sendable {
    public var shown: Bool = false
    public var symbol: String = "bubble.left.and.text.bubble.right"
    public var title: String = "New Chat"
    public var message: String = ""
    /// Drafts a click puts in the field (a graph helper's, a prompt chat's).
    public var suggestions: [String] = []
    public var button: ChatButtonSpec?

    public init() {}
}

/// The composer and what sits above and under it.
public struct ChatComposerData: Equatable, Sendable {
    public var draft: String = ""
    /// Bumped when main changes the draft (a suggestion, ↑, a follow-up): the editor takes the text then.
    public var draftRevision: Int = 0
    public var placeholder: String = "Message the model…  (⇧↩ for a new line)"
    /// A reply streams: Stop shows.
    public var running: Bool = false
    /// Text typed while it streams: Send queues it.
    public var queues: Bool = false
    public var canSend: Bool = false
    public var sendHelp: String = "Send (↩)"
    public var notices: [ChatNotice] = []
    public var attachments: [ChatAttachmentSpec] = []
    public var preparing: String = ""
    /// What the message replies to ("" for nothing).
    public var quoteTitle: String = ""
    public var quoteText: String = ""
    /// A message typed while a reply streamed, sent when it ends.
    public var queued: String = ""
    public var queuedTitle: String = ""
    public var suggestions: [ChatSuggestionSpec] = []
    // The bar under the field
    public var modeTitle: String = ""
    public var modeSymbol: String = ""
    /// "warning", "accent" or "" (secondary).
    public var modeTone: String = ""
    public var modeHelp: String = ""
    public var modeMenu: [ChatMenuEntry] = []
    public var effortTitle: String = ""
    public var effortHelp: String = ""
    public var effortMenu: [ChatMenuEntry] = []
    /// The context ring: the share used (-1 hides it), its words and parts.
    public var contextShare: Float = -1
    public var contextText: String = ""
    public var contextHelp: String = ""
    public var contextDetail: String = ""
    public var contextNote: String = ""
    public var contextParts: [ChatContextPart] = []
    public var contextCompactAt: Float = 0.8
    public var showsCompact: Bool = false
    public var compacting: Bool = false
    public var canCompact: Bool = true
    public var coldHint: String = ""
    public var coldHelp: String = ""
    public var canDictate: Bool = false
    public var dictating: Bool = false
    // Above the field
    public var todosTitle: String = ""
    public var todos: [PlanItem] = []
    public var todosCollapsed: Bool = false
    public var trust: String = ""
    public var card: ChatCardSpec?
    public var bar: [ChatBarRow] = []
    /// Focus the field (bumped).
    public var focusRevision: Int = 0
    /// A question card waits: ↩ in an empty field does nothing; Esc does not stop the reply while a card waits.
    public var cardWaits: Bool = false
    /// Agent chats cycle the mode with ⇧⇥.
    public var cyclesMode: Bool = false

    public init() {}
}

/// The transcript's requests: a row to bring into view and flash.
public struct ChatTranscriptRequest: Equatable, Sendable {
    public var row: String = ""
    /// "top", "center" or "bottom".
    public var anchor: String = "center"
    public var highlight: String = ""
    public var revision: Int = 0

    public init() {}
}

/// What one row of the transcript shows. A message is several rows (a reply's text, each tool step, its foot), so only
/// what is near the view is built.
public struct ChatRowData: Equatable, Sendable {
    public enum Kind: String, Sendable, Equatable {
        case user, reply, step, looks, foot, event, summary, status, followUps, widget
    }

    public var kind: Kind = .reply
    /// Space above it.
    public var gap: Float = 0
    public var turn: String = ""
    /// The reply's Markdown, a user's text, a summary, an event's text.
    public var text: String = ""
    /// Who wrote it ("You", the model, a character), a step's title, an event's title.
    public var title: String = ""
    public var detail: String = ""
    public var help: String = ""
    /// Flashed: a quote's original.
    public var highlighted: Bool = false
    public var streaming: Bool = false
    public var buttons: [ChatButtonSpec] = []
    /// Buttons always shown under it (a long message's Show more and Open).
    public var extraButtons: [ChatButtonSpec] = []
    public var menu: [ChatMenuEntry] = []
    public var attachments: [ChatAttachmentSpec] = []
    // A user message
    public var quoteTitle: String = ""
    public var quoteText: String = ""
    public var quoteAction: String = ""
    public var editing: Bool = false
    /// "2 / 3" between versions, with the actions of ‹ and ›.
    public var versions: String = ""
    public var previousVersion: String = ""
    public var nextVersion: String = ""
    // A reply
    public var thinking: String = ""
    public var thinkingLive: Bool = false
    public var thinkingSummary: String = ""
    /// What the request waits for (a GPU, the weights), while nothing has come yet.
    public var waiting: String = ""
    public var notice: String = ""
    /// A coding chat: shell code blocks get Run.
    public var runsCode: Bool = false
    /// How many of the text's code blocks are closed (a fence still being written gets no Run).
    public var closedCodeBlocks: Int = 0

    /// The fenced blocks of `markdown` that have their closing fence.
    public static func closedCodeBlocks(in markdown: String) -> Int {
        var fences = 0
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.drop { $0 == " " }
            if line.count - t.count <= 3, t.hasPrefix("```") || t.hasPrefix("~~~") { fences += 1 }
        }
        return fences / 2
    }
    // A tool step
    public var name: String = ""
    /// "running", "waiting", "done", "failed", "denied".
    public var status: String = "done"
    public var added: Int = 0
    public var removed: Int = 0
    public var review: String = ""
    public var reviewAllowed: Bool = true
    public var expanded: Bool = false
    public var toggleAction: String = ""
    /// Under the closed step: a diff, a command's last lines, a subagent's steps, its short result line.
    public var diff: [DiffLine] = []
    public var diffTitle: String = ""
    public var lines: [String] = []
    public var linesMono: Bool = false
    public var moreTitle: String = ""
    public var resultLine: String = ""
    public var failed: Bool = false
    /// Opened: what it was given and what it returned.
    public var arguments: String = ""
    public var result: String = ""
    // A permission waiting on its step
    public var asking: Bool = false
    public var permissionQuestion: String = ""
    public var permissionNotes: [ChatNotice] = []
    public var permissionAlways: String = ""
    // A question (`ask_user`)
    public var questions: [ChatQuestionSpec] = []
    // A plan (`exit_plan`)
    public var plan: String = ""
    public var planStatus: String = ""
    public var planOpen: String = ""
    // To-dos (`todo_write`, the status line)
    public var todos: [PlanItem] = []
    // A reply's foot
    public var error: String = ""
    public var errorDetail: String = ""
    /// Try Again, Compact.
    public var errorButtons: [ChatButtonSpec] = []
    /// A plan-mode reply that wrote its plan as text: Approve offers it as the plan.
    public var adoptPlan: Bool = false
    public var stats: String = ""
    public var statsHelp: String = ""
    public var followUps: [String] = []
    /// The newest run's buttons stay shown; older ones show while the pointer is over the reply.
    public var latest: Bool = false
    public var anchor: String = ""

    public init(kind: Kind = .reply) { self.kind = kind }

    /// The same row with another text: a reply streaming changes nothing else.
    public func sameExceptText(_ other: ChatRowData) -> Bool {
        var a = self
        var b = other
        a.text = ""
        b.text = ""
        a.thinking = ""
        b.thinking = ""
        a.closedCodeBlocks = 0
        b.closedCodeBlocks = 0
        return a == b
    }
}

/// One `ask_user` question.
public struct ChatQuestionSpec: Equatable, Sendable {
    public var header: String
    public var question: String
    public var multiSelect: Bool
    public var options: [ChoiceOption]

    public init(header: String, question: String, multiSelect: Bool, options: [ChoiceOption]) {
        self.header = header
        self.question = question
        self.multiSelect = multiSelect
        self.options = options
    }
}

/// The full-window media viewer: the items and the one shown.
public struct ChatMediaItem: Equatable, Sendable {
    public var path: String
    public var title: String
    public var kind: ChatAttachmentSpec.Kind

    public init(path: String, title: String, kind: ChatAttachmentSpec.Kind) {
        self.path = path
        self.title = title
        self.kind = kind
    }
}
