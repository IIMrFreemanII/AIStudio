import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

// What a coding chat's side panel shows (docs/metalgraphics-migration-plan.md, phase 5.5), as plain values the app's
// bridge writes on main and the panel reads on the window's thread. Actions are names the bridge's mirror runs
// (`ChatAction.invoke`, "side/…"); text the user types comes back as `ChatAction.field`.

/// A field's text both ways: the tree reports what is typed (`ChatAction.field`); main bumps `revision` when it changes
/// the text itself (a cleared filter, a drafted commit message), and only then does the field take it.
public struct SideText: Equatable, Sendable {
    public var text: String = ""
    public var revision: Int = 0
    public init(_ text: String = "", revision: Int = 0) {
        self.text = text
        self.revision = revision
    }
}

/// A colour by its role, for a status letter or a line: "success", "warning", "destructive", "accent", "secondary",
/// "tertiary" or "" (the label's).
public typealias SideTone = String

/// One of the rail's items: a pane (its count or a dot), or the flow run's.
public struct SideRailItem: Equatable, Sendable {
    /// The pane's name: files, changes, plans, web, terminal, flow.
    public var id: String = ""
    public var title: String = ""
    public var symbol: String = ""
    /// "" none, "•" a dot, else the count's text.
    public var badge: String = ""
    public var selected: Bool = false
    public var help: String = ""
    public var label: String = ""
    /// A flow run's status ("running", "done", "failed", "stopped"): its glyph instead of the symbol.
    public var flowStatus: String = ""
    public init() {}
}

// MARK: Files

/// The Files pane beyond its rows.
public struct SideFilesData: Equatable, Sendable {
    public var refreshing: Bool = false
    /// "" while there are rows; else what shows in their place ("No files", "No matches", "No project folder").
    public var empty: String = ""
    public var emptySymbol: String = "folder"
    /// A file is open: the editor area sits under the tree.
    public var editing: Bool = false
    /// The row to bring into view (the active file), and when it changed.
    public var reveal: String = ""
    public var revealRevision: Int = 0
    public init() {}
}

/// A row of the tree: a folder or a file.
public struct SideFileRow: Equatable, Sendable, Identifiable {
    /// The path and what the row shows, so a row whose look changed is made again.
    public var id: String { "\(self.path)|\(self.open)|\(self.selected)|\(self.mark)" }
    public var path: String = ""
    public var name: String = ""
    public var depth: Int = 0
    public var folder: Bool = false
    public var open: Bool = false
    public var selected: Bool = false
    /// Git's letter (M, A, U, D, R, !) or "•" for a folder holding changes; "" for none.
    public var mark: String = ""
    public var markTone: SideTone = ""
    /// The row's menu (Mention in Message, Open in Default App, Reveal in Finder, Copy Path…).
    public var menu: [ChatMenuEntry] = []
    public init() {}
}

/// One open file's tab.
public struct SideFileTab: Equatable, Sendable {
    public var path: String = ""
    public var title: String = ""
    public var active: Bool = false
    /// Replaced by the next file opened from the tree until it is kept (a double click or an edit).
    public var transient: Bool = false
    public var dirty: Bool = false
    public var deleted: Bool = false
    public init() {}
}

/// A bar over the editor: a conflict, a deleted file, why it is read-only, a short notice.
public struct SideEditorBar: Equatable, Sendable {
    public var message: String = ""
    public var buttons: [ChatButtonSpec] = []
    public var anchor: String = ""
    public init() {}
}

/// The editor area: the tabs and the active file's preview.
public struct SideEditorData: Equatable, Sendable {
    public var tabs: [SideFileTab] = []
    /// Widen took the pane to nearly the window's width (Restore Width puts it back).
    public var widened: Bool = false
    public var preview: SidePreviewData = SidePreviewData()
    public init() {}
}

/// A file shown read-only or in the code editor. `kind` is text, markdown, image, video, audio, pdf, other (Quick
/// Look), model3d, missing or "" for none.
public struct SidePreviewData: Equatable, Sendable {
    public var kind: String = ""
    /// The project-relative path ("" outside a project) and the file's own path.
    public var path: String = ""
    public var file: String = ""
    public var title: String = ""
    /// Bumped when the file may have changed: a picture or a rendering is read again.
    public var revision: Int = 0
    /// The native view's name in the chat's hosts (the code editor, a PDF, Quick Look, a 3D model); "" for none.
    public var host: String = ""
    /// A Markdown file: its rendering (false) or its source in the editor (true).
    public var source: Bool = false
    /// A Markdown file's text, rendered.
    public var markdown: String = ""
    /// The editor is still reading the file, or can't show it (a binary file).
    public var loading: Bool = false
    public var error: String = ""
    public var bar: SideEditorBar? = nil
    /// Lines are selected in the editor: Reply (⌘L) quotes them.
    public var canReply: Bool = false
    /// Mention in Message is offered (a project file).
    public var mention: Bool = false
    public init() {}
}

// MARK: Changes

/// A choice of a segmented control: its value and its title.
public struct SideOption: Equatable, Sendable {
    public var id: String
    public var title: String
    public init(_ id: String, _ title: String) {
        self.id = id
        self.title = title
    }
}

/// A pull request's pill: its number and state; a click opens it.
public struct SidePullRequest: Equatable, Sendable {
    public var number: Int = 0
    public var state: String = ""
    public var tone: SideTone = "secondary"
    /// Checks are running: a spinner beside the state.
    public var running: Bool = false
    public var title: String = ""
    public var help: String = ""
    public init() {}
}

/// The Changes pane beyond its rows.
public struct SideChangesData: Equatable, Sendable {
    /// A git repository (else the pane says how to make one).
    public var repo: Bool = false
    public var refreshing: Bool = false
    public var scopes: [SideOption] = []
    public var scope: String = "uncommitted"
    public var error: String = ""
    /// "" while there are changes; else what shows ("No changes") and the line under it.
    public var empty: String = ""
    public var emptyMessage: String = ""
    /// The commit box (uncommitted changes only).
    public var commitShown: Bool = false
    public var commitTitle: String = "Commit"
    public var commitEnabled: Bool = false
    public var commitHelp: String = ""
    public var pushEnabled: Bool = false
    public var drafting: Bool = false
    public var draftEnabled: Bool = false
    public var draftHelp: String = ""
    /// The co-author line the commit gets ("" none).
    public var coAuthor: String = ""
    /// Under the commit box: "pr" (the pull request), "create" (Create Pull Request…), "gh" (why not), or "".
    public var footer: String = ""
    public var pr: SidePullRequest = SidePullRequest()
    public init() {}
}

/// A changed file.
public struct SideChangeRow: Equatable, Sendable, Identifiable {
    public var id: String { "\(self.path)|\(self.selected)|\(self.included.map { $0 ? "1" : "0" } ?? "-")|\(self.letter)|\(self.added)|\(self.removed)" }
    public var path: String = ""
    public var name: String = ""
    public var folder: String = ""
    public var letter: String = ""
    public var tone: SideTone = ""
    public var added: String = ""
    public var removed: String = ""
    public var selected: Bool = false
    /// Uncommitted: ticked for the next commit; nil against the base branch (no box).
    public var included: Bool? = nil
    public var menu: [ChatMenuEntry] = []
    public init() {}
}

/// The selected change's diff.
public struct SideDiffData: Equatable, Sendable {
    public var path: String = ""
    /// "loading", "binary", "lines" or "" (nothing selected).
    public var state: String = ""
    public var lines: [DiffLine] = []
    /// Lines left out of a huge diff.
    public var more: Int = 0
    public init() {}
}

// MARK: Plans

public struct SidePlanRow: Equatable, Sendable, Identifiable {
    public var id: String { "\(self.callID)|\(self.selected)|\(self.status)|\(self.line)" }
    public var callID: String = ""
    public var title: String = ""
    public var line: String = ""
    /// "waiting", "running", "approved" or "other": the row's glyph.
    public var status: String = ""
    public var selected: Bool = false
    public var menu: [ChatMenuEntry] = []
    public init() {}
}

/// The Plans pane: its rows, and the selected plan.
public struct SidePlansData: Equatable, Sendable {
    public var count: Int = 0
    /// No plan: Switch to Plan Mode (nil when already in it).
    public var planMode: ChatButtonSpec? = nil
    public var callID: String = ""
    public var status: String = ""
    public var statusLine: String = ""
    public var markdown: String = ""
    public var menu: [ChatMenuEntry] = []
    /// It waits for an answer: Approve (in a mode) and Keep Planning.
    public var waiting: Bool = false
    public init() {}
}

// MARK: The flow run

public struct SideFlowAgent: Equatable, Sendable {
    public var id: String = ""
    public var label: String = ""
    public var status: String = ""
    public var edit: Bool = false
    public var tokens: String = ""
    public var tokensHelp: String = ""
    public var duration: String = ""
    public var last: String = ""
    public var lastFailed: Bool = false
    public var branch: String = ""
    public var open: Bool = false
    public var steps: [String] = []
    /// What it ended with: JSON, else its text; and its error.
    public var output: String = ""
    public var outputMono: Bool = false
    public var error: String = ""
    public init() {}
}

public struct SideFlowGroup: Equatable, Sendable {
    public var title: String = ""
    public var agents: [SideFlowAgent] = []
    public init() {}
}

/// A flow run's pane: every agent by phase, live.
public struct SideFlowData: Equatable, Sendable {
    public var name: String = ""
    public var status: String = ""
    public var statusTitle: String = ""
    public var statusTone: SideTone = ""
    public var clock: String = ""
    public var cost: String = ""
    public var canStop: Bool = false
    public var empty: String = ""
    public var groups: [SideFlowGroup] = []
    public var logs: [String] = []
    public var error: String = ""
    public var result: String = ""
    public init() {}
}

// MARK: The browser and the terminal

/// The Browser tab's bar and page.
public struct SideWebData: Equatable, Sendable {
    /// The page's native view ("" before the page is made).
    public var host: String = ""
    public var hasURL: Bool = false
    public var canBack: Bool = false
    public var canForward: Bool = false
    public var loading: Bool = false
    public var progress: Float = 0
    /// The address field's icon: a lock, a document, a globe.
    public var icon: String = "globe"
    public var error: String = ""
    /// What was typed is no web address.
    public var addressError: Bool = false
    public init() {}
}

public struct SideTerminalTab: Equatable, Sendable {
    public var id: String = ""
    public var title: String = ""
    public var help: String = ""
    public var running: Bool = false
    public var active: Bool = false
    public init() {}
}

/// The Terminal tab: the chat's terminals and the one shown.
public struct SideTerminalData: Equatable, Sendable {
    public var tabs: [SideTerminalTab] = []
    /// The shown terminal's native view ("" for none).
    public var host: String = ""
    /// The shown shell exited: why ("The shell exited (code 3)"), with Restart.
    public var exited: String = ""
    public init() {}
}

/// A coding chat's side panel: the pane shown (or none), its width, the rail, and each pane's data. Written on main by
/// the app's bridge; only the pane shown is kept up to date.
@Model
public final class CodingSideModel {
    /// files, changes, plans, web, terminal, flow; "" while the panel is hidden (the rail stays).
    public var pane: String = ""
    public var width: Float = 340
    public var rail: [SideRailItem] = []
    public var toggleHelp: String = "Show the side panel (⌥⌘S)"

    public var files: SideFilesData = SideFilesData()
    public var fileRows: [SideFileRow] = []
    public var filter: SideText = SideText()
    /// The tree's height while a file is open under it.
    public var treeHeight: Float = 200
    public var editor: SideEditorData = SideEditorData()

    public var changes: SideChangesData = SideChangesData()
    public var changeRows: [SideChangeRow] = []
    public var diff: SideDiffData = SideDiffData()
    public var commit: SideText = SideText()

    public var planRows: [SidePlanRow] = []
    public var plans: SidePlansData = SidePlansData()

    public var flow: SideFlowData = SideFlowData()

    public var web: SideWebData = SideWebData()
    public var address: SideText = SideText()

    public var terminal: SideTerminalData = SideTerminalData()

    public init() {}
}

/// The side panel's sizes, as the SwiftUI panel had them.
public enum CodingSideMetrics {
    public static let railWidth: Float = 40
    public static let headerHeight: Float = 38
    public static let minWidth: Float = 300
    public static let maxWidth: Float = 1000
}
