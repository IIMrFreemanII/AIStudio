import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import CodeEditing
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGDesign
import MGSurfaces
import Observation
import PDFKit
import QuickLookUI

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// A coding chat's side panel on its MetalGraphics surface (docs/metalgraphics-migration-plan.md, phase 5.5): writes
/// the chat's `CodingSideModel` on main and does what the panel asks ("side/…" actions, its fields). Each part (the
/// rail, a pane, the editor) is mirrored on its own, once per main-queue turn, and only while it shows: a token
/// streaming into the transcript reaches the rail's counts, not the file tree.
@MainActor
final class SideMirror {
    enum Part: CaseIterable { case rail, files, editor, changes, plans, flow, web, terminal }

    let doc: ChatDocument
    let chat: ChatSurfaceChat
    weak var app: AppModel?
    var side: CodingSideModel { self.chat.side }
    private var pending: Set<Part> = []
    private var scheduled = false
    private(set) var detached = false
    /// The tree's row the keyboard is on when it is a folder (else the active file's).
    var cursor: String?
    /// What each field last reported, so main's own changes are told apart (`SideText.revision`).
    var reported: [String: String] = [:]
    /// The web address as typed (Return opens it).
    var addressDraft = ""
    private var shownURL: URL??
    private var revealed: String?
    /// Markdown files shown as their source.
    var markdownSource: Set<String> = []
    private var loading: Set<ObjectIdentifier> = []
    private var seenRevision: [String: Int] = [:]
    private var diffsRunning: Set<String> = []
    private var planCount: (key: String, count: Int) = ("", 0)
    private var kinds: [String: (Int, PreviewKind, Bool)] = [:]
    private var flowTicker: Timer?
    private var lastPane: String?
    private var terminalFocused: UUID?
    /// The PDF and Quick Look views of files previewed, by path.
    private var previews: [String: (view: NSView, revision: Int)] = [:]
    /// The names of the native hosts this mirror put in the chat.
    private var hostNames: Set<String> = []
    private var codeNames: Set<String> = []
    private var shown3D: URL?

    init(doc: ChatDocument, chat: ChatSurfaceChat, app: AppModel) {
        self.doc = doc
        self.chat = chat
        self.app = app
        let height = AppDefaults.shared.object(forKey: "filesTreeHeight") as? Double ?? 200
        put(self.side, \.treeHeight, Float(height))
        for part in Part.allCases { self.run(part) }
    }

    func detach() {
        self.drop3D()
        self.detached = true
        self.flowTicker?.invalidate()
        self.flowTicker = nil
    }

    var chats: ChatsModel? { self.app?.chatsModel }

    // MARK: Mirroring

    func schedule(_ part: Part) {
        guard !self.detached else { return }
        self.pending.insert(part)
        guard !self.scheduled else { return }
        self.scheduled = true
        DispatchQueue.main.async {
            self.scheduled = false
            let parts = self.pending
            self.pending = []
            for part in Part.allCases where parts.contains(part) { self.run(part) }
        }
    }

    func scheduleAll() { for part in Part.allCases { self.schedule(part) } }

    /// Writes a part now, and again when what it read changes.
    func run(_ part: Part) {
        guard !self.detached, let chats else { return }
        withObservationTracking {
            switch part {
            case .rail: self.mirrorRail(chats)
            case .files: self.mirrorFiles(chats)
            case .editor: self.mirrorEditor(chats)
            case .changes: self.mirrorChanges(chats)
            case .plans: self.mirrorPlans(chats)
            case .flow: self.mirrorFlow(chats)
            case .web: self.mirrorWeb(chats)
            case .terminal: self.mirrorTerminal(chats)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.schedule(part) }
        }
    }

    private var pane: SidePanel? { self.chats.map { $0.sidePanelShown(self.doc) } == true ? self.doc.sidePanel : nil }

    /// A field's text from main: the field takes it only when main changed it (not when it is what was typed).
    func text(_ name: String, _ value: String, _ path: ReferenceWritableKeyPath<CodingSideModel, SideText>) {
        var t = self.side[keyPath: path]
        guard t.text != value else { return }
        if value != self.reported[name] { t.revision += 1 }
        t.text = value
        put(self.side, path, t)
    }

    // MARK: The rail

    private func mirrorRail(_ chats: ChatsModel) {
        let doc = self.doc
        let shown = chats.sidePanelShown(doc)
        let pane = doc.sidePanel
        var items: [SideRailItem] = []
        for tab in SidePanel.allCases where tab != .flow {
            var item = SideRailItem()
            item.id = tab.rawValue
            item.title = tab.title
            item.symbol = tab.symbol
            item.selected = shown && pane == tab
            var count = 0
            switch tab {
            case .changes: count = doc.git?.status.files.count ?? 0
            case .plans: count = self.plansCount(chats)
            case .terminal: count = doc.terminals.count >= 2 ? doc.terminals.count : 0
            case .web: item.badge = doc.webPage?.loading == true ? "•" : ""
            case .files, .flow: break
            }
            if count > 0 { item.badge = count > 99 ? "99+" : "\(count)" }
            item.help = tab.shortcut.map { "\(tab.title) (\($0))" } ?? tab.title
            item.label = count > 0 ? "\(tab.title), \(count)" : tab.title
            items.append(item)
        }
        if let id = doc.flowPanelRunID {
            var item = SideRailItem()
            item.id = SidePanel.flow.rawValue
            item.title = "Flow"
            item.symbol = SidePanel.flow.symbol
            item.selected = shown && pane == .flow
            let run = chats.flowController(id)?.run
            item.flowStatus = run?.status.rawValue ?? ""
            item.help = "Flow" + (run.map { ": \($0.meta.name)" } ?? "")
            item.label = "Flow"
            items.append(item)
        }
        put(self.side, \.rail, items)
        put(self.side, \.toggleHelp, shown ? "Hide the side panel (⌥⌘S)" : "Show the side panel (⌥⌘S)")
        let name = shown ? (pane?.rawValue ?? "") : ""
        if let pane { put(self.side, \.width, Float(SidePanelWidths.width(pane))) }
        put(self.side, \.pane, name)
        if name != self.lastPane {
            let first = self.lastPane == nil
            self.lastPane = name
            if !first { self.scheduleAll() }
            if pane == .terminal, shown { chats.focusTerminal(doc) }
        }
    }

    /// The plans' count, read again only when the transcript gains a turn or a call.
    private func plansCount(_ chats: ChatsModel) -> Int {
        let turns = self.doc.transcript.turns
        let key = "\(turns.count)|\(turns.last?.toolCalls.count ?? 0)|\(turns.last?.toolStatus ?? "")|\(self.doc.plan?.callID ?? "")"
        if key != self.planCount.key { self.planCount = (key, chats.plans(self.doc).count) }
        return self.planCount.count
    }

    // MARK: Files

    private func mirrorFiles(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .files else { return }
        var data = SideFilesData()
        data.refreshing = doc.filesRefreshing
        let active = doc.openFiles.list.active
        data.editing = active != nil && !doc.editorExpanded
        var rows: [SideFileRow] = []
        if let tree = doc.fileTree {
            let marks = Self.marks(doc.git)
            let cur = self.cursor ?? active
            for r in tree.rows(expanded: doc.expandedFolders, filter: doc.fileFilter) {
                var row = SideFileRow()
                row.path = r.path
                row.name = r.name
                row.depth = r.depth
                row.folder = r.isFolder
                row.open = r.open
                row.selected = r.path == cur
                if r.isFolder {
                    if marks.folders.contains(r.path) { row.mark = "•"; row.markTone = "warning" }
                } else if let change = marks.files[r.path] {
                    (row.mark, row.markTone) = GitFacts.letter(change.kind)
                }
                row.menu = self.fileMenu(r.path, folder: r.isFolder)
                rows.append(row)
            }
            if rows.isEmpty {
                data.empty = doc.fileFilter.isEmpty ? "No files" : "No matches"
                data.emptySymbol = "doc.text.magnifyingglass"
            }
        } else {
            data.empty = "No project folder"
            data.emptySymbol = "folder"
        }
        if active != self.revealed {
            self.revealed = active
            if let active {
                self.cursor = nil
                data.reveal = active
                data.revealRevision = self.side.files.revealRevision + 1
            }
        } else {
            data.reveal = self.side.files.reveal
            data.revealRevision = self.side.files.revealRevision
        }
        put(self.side, \.fileRows, rows)
        put(self.side, \.files, data)
        self.text("files.filter", doc.fileFilter, \.filter)
    }

    static func marks(_ git: GitState?) -> (files: [String: GitChange], folders: Set<String>) {
        var files: [String: GitChange] = [:]
        var folders: Set<String> = []
        for c in git?.status.files ?? [] {
            files[c.path] = c
            folders.formUnion(FileTree.parents(of: c.path))
        }
        return (files, folders)
    }

    private func fileMenu(_ path: String, folder: Bool) -> [ChatMenuEntry] {
        guard self.doc.projectURL != nil else { return [] }
        var out: [ChatMenuEntry] = []
        if !folder {
            out.append(.item("Mention in Message", "side/files:mention:" + path))
            if ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) {
                out.append(.item("Open in Browser Tab", "side/files:browser:" + path))
            }
            out.append(.item("Open in Default App", "side/files:openDefault:" + path))
        }
        out.append(.item("Reveal in Finder", "side/files:reveal:" + path))
        out.append(.separator)
        out.append(.item("Copy Relative Path", "side/files:copyRel:" + path))
        out.append(.item("Copy Full Path", "side/files:copyFull:" + path))
        return out
    }

    // MARK: The editor

    private func mirrorEditor(_ chats: ChatsModel) {
        let doc = self.doc
        let list = doc.openFiles.list
        let expanded = doc.editorExpanded
        guard (self.pane == .files || expanded), let root = doc.projectURL else { return }
        var data = SideEditorData()
        let names = Dictionary(grouping: list.tabs, by: { ($0 as NSString).lastPathComponent }).mapValues(\.count)
        for rel in list.tabs {
            var tab = SideFileTab()
            tab.path = rel
            let name = (rel as NSString).lastPathComponent
            let folder = ((rel as NSString).deletingLastPathComponent as NSString).lastPathComponent
            tab.title = names[name, default: 0] > 1 && !folder.isEmpty ? "\(folder)/\(name)" : name
            tab.active = rel == list.active
            tab.transient = list.isTransient(rel)
            let buffer = doc.openFiles.buffers[rel]
            tab.dirty = buffer?.isDirty == true
            tab.deleted = buffer?.state == .deleted
            data.tabs.append(tab)
        }
        data.widened = doc.filesWideRestore != nil
        if let rel = list.active {
            data.preview = self.preview(chats, rel: rel, url: root.appendingPathComponent(rel))
        }
        if data.preview.kind != "model3d" { self.drop3D() }
        self.keepHosts("code:", Set(list.tabs.map { "code:" + $0 }))
        self.keepCodes(Set(list.tabs.map { "code:" + $0 }))
        put(self.side, \.editor, data)
    }

    private func preview(_ chats: ChatsModel, rel: String, url: URL) -> SidePreviewData {
        var p = SidePreviewData()
        p.path = rel
        p.file = url.path
        p.title = rel
        p.mention = true
        p.revision = self.doc.filesRevision
        let (kind, exists) = self.kind(rel, url)
        guard exists else {
            p.kind = "missing"
            return p
        }
        switch kind {
        case .image: p.kind = "image"
        case .video: p.kind = "video"
        case .audio: p.kind = "audio"
        case .pdf:
            p.kind = "pdf"
            p.host = self.previewHost(url, pdf: true)
        case .other:
            p.kind = "other"
            p.host = self.previewHost(url, pdf: false)
        case .model3d:
            p.kind = "model3d"
            p.host = self.model3DHost(url)
        case .markdown, .text:
            p.kind = kind == .markdown ? "markdown" : "text"
            p.source = kind == .markdown && self.markdownSource.contains(rel)
            guard let buffer = chats.fileBuffer(self.doc, rel) else {
                p.error = "Couldn't read the file."
                return p
            }
            self.load(buffer, rel)
            p.loading = !buffer.loaded
            p.error = buffer.loadError ?? ""
            if kind == .markdown, buffer.loaded {
                _ = buffer.revision
                p.markdown = buffer.text
            }
            p.host = "code:" + rel
            if buffer.loaded, buffer.loadError == nil {
                // The editor's document follows the buffer (`SideCodeBridge`); one per buffer, so a chat made again
                // shows the same editor.
                let sync = SideCodeBridge.sync(for: buffer)
                if self.chat.code(p.host) !== sync { self.chat.setCode(p.host, sync) }
                SideCodeBridge.update(buffer, path: rel, replies: ChatQuoting.active)
            }
            p.bar = self.bar(buffer)
            p.canReply = buffer.selection.length > 0 && ChatQuoting.active
        }
        return p
    }

    /// A file's kind and whether it is there, read again when the agent may have changed files.
    private func kind(_ rel: String, _ url: URL) -> (PreviewKind, Bool) {
        let revision = self.doc.filesRevision
        if let k = self.kinds[rel], k.0 == revision { return (k.1, k.2) }
        let exists = FileManager.default.fileExists(atPath: url.path)
        let kind = exists ? PreviewKind.of(url) : .other
        self.kinds[rel] = (revision, kind, exists)
        return (kind, exists)
    }

    /// Reads the buffer's file once, and again (read-only) or against the disk (editable) when the agent may have
    /// changed it.
    private func load(_ buffer: FileBuffer, _ rel: String) {
        let key = ObjectIdentifier(buffer)
        if !buffer.loaded, !self.loading.contains(key) {
            self.loading.insert(key)
            Task { @MainActor [weak self] in
                await buffer.load()
                self?.loading.remove(key)
            }
        }
        let revision = self.doc.filesRevision
        if let seen = self.seenRevision[rel], seen != revision, buffer.loaded {
            Task { await buffer.reloadFromDisk() }
        }
        self.seenRevision[rel] = revision
    }

    private func bar(_ buffer: FileBuffer) -> SideEditorBar? {
        var bar = SideEditorBar()
        switch buffer.state {
        case .conflict:
            bar.message = "This file changed on disk and your edits overlap."
            bar.buttons = [ChatButtonSpec("Keep Mine", action: "side/editor:keepMine", help: "Write your version over the disk's"),
                           ChatButtonSpec("Use Disk Version", action: "side/editor:useDisk", help: "Take the disk's version; your edits go")]
            bar.anchor = "editor-conflict"
        case .deleted:
            bar.message = "This file was deleted."
            bar.buttons = [ChatButtonSpec("Save Again", action: "side/editor:saveAgain", help: "Write the file again")]
            bar.anchor = "editor-deleted"
        default:
            switch buffer.mode {
            case .readOnly(let m), .partial(let m):
                bar.message = m
                bar.anchor = "editor-mode"
            default:
                guard let note = buffer.note else { return nil }
                bar.message = note
                bar.anchor = "editor-note"
            }
        }
        return bar
    }

    private func previewHost(_ url: URL, pdf: Bool) -> String {
        let name = (pdf ? "pdf:" : "ql:") + url.path
        let revision = self.doc.filesRevision
        if let shown = self.previews[name] {
            if shown.revision != revision {
                if let v = shown.view as? PDFView { v.document = PDFDocument(url: url) }
                if let v = shown.view as? QLPreviewView { v.previewItem = url as NSURL; v.refreshPreviewItem() }
                self.previews[name] = (shown.view, revision)
            }
        } else {
            let view: NSView
            if pdf {
                let v = PDFView()
                v.autoScales = true
                v.displayMode = .singlePageContinuous
                v.backgroundColor = .clear
                v.document = PDFDocument(url: url)
                view = v
            } else {
                let v = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
                v.autostarts = true
                v.previewItem = url as NSURL
                view = v
            }
            self.previews[name] = (view, revision)
            self.chat.setHost(name, NativeViewHost(view, label: pdf ? "PDF" : "Quick Look", scrolling: .view))
        }
        return name
    }

    /// The 3D viewer (MGSurfaces' `Model3DPane`, a `Viewer3DBridge` slot of this chat's) shows the model; its id.
    private func model3DHost(_ url: URL) -> String {
        let id = "file-" + self.chat.id
        if self.shown3D != url {
            self.shown3D = url
            Viewer3DBridge.current?.show(url, in: id)
        }
        return id
    }

    /// A 3D model shown no more: the viewer lets it go.
    private func drop3D() {
        guard self.shown3D != nil else { return }
        self.shown3D = nil
        Viewer3DBridge.current?.show(nil, in: "file-" + self.chat.id)
    }

    // MARK: Changes

    private var scope: ChangesScope {
        guard let git = self.doc.git, self.doc.changesScope == .base, !(git.onBase && git.aheadOfBase == 0) else { return .uncommitted }
        return .base
    }

    private func mirrorChanges(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .changes else { return }
        var data = SideChangesData()
        data.refreshing = doc.gitRefreshing
        data.error = doc.gitError ?? ""
        var rows: [SideChangeRow] = []
        var diff = SideDiffData()
        if let git = doc.git {
            data.repo = true
            let scope = self.scope
            data.scope = scope == .base ? "base" : "uncommitted"
            data.scopes = [SideOption("uncommitted", "Uncommitted (\(git.status.files.count))")]
            if !(git.onBase && git.aheadOfBase == 0) { data.scopes.append(SideOption("base", "vs \(git.base) (\(git.baseChanges.count))")) }
            let files = scope == .base ? git.baseChanges : git.status.files
            if files.isEmpty {
                data.empty = "No changes"
                data.emptyMessage = scope == .base ? "Nothing differs from \(git.base)." : ""
            } else {
                let selected = files.first { $0.path == doc.selectedChange } ?? files[0]
                for c in files {
                    var row = SideChangeRow()
                    row.path = c.path
                    row.name = (c.path as NSString).lastPathComponent
                    row.folder = (c.path as NSString).deletingLastPathComponent
                    (row.letter, row.tone) = GitFacts.letter(c.kind)
                    row.added = c.added.map { "+\($0)" } ?? ""
                    row.removed = c.removed.map { "−\($0)" } ?? ""
                    row.selected = c.path == selected.path
                    row.included = scope == .uncommitted ? !doc.commitExcluded.contains(c.path) : nil
                    row.menu = self.changeMenu(c, scope: scope)
                    rows.append(row)
                }
                diff = self.diff(git, selected, scope: scope)
            }
            if scope == .uncommitted && !git.status.files.isEmpty {
                data.commitShown = true
                let total = git.status.files.count
                let picked = git.status.files.filter { !doc.commitExcluded.contains($0.path) }.count
                let empty = doc.commitDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                data.commitTitle = picked == total ? "Commit" : "Commit \(picked) of \(total)"
                data.commitEnabled = !empty && picked > 0
                data.commitHelp = picked == total ? "Commit all the changed files" : "Commit the ticked files; the others stay uncommitted"
                data.pushEnabled = !empty && git.status.branch != nil
                data.drafting = doc.drafting
                data.draftEnabled = doc.modelKey != nil && !doc.drafting
                let modelName = doc.modelKey.flatMap { chats.llm.model($0)?.name } ?? doc.transcript.modelID ?? "the model"
                data.draftHelp = "Write the message with \(modelName)"
                data.coAuthor = chats.gitCoAuthorLine(for: doc) ?? ""
            }
            if let pr = git.pr {
                data.footer = "pr"
                var pill = SidePullRequest()
                pill.number = pr.number
                (pill.state, pill.tone, pill.running) = GitFacts.pullRequestState(pr)
                pill.title = pr.title
                pill.help = GitFacts.pullRequestHelp(pr)
                data.pr = pill
            } else if !git.onBase && git.aheadOfBase > 0 {
                data.footer = git.ghReady ? "create" : "gh"
            }
        }
        put(self.side, \.changeRows, rows)
        put(self.side, \.diff, diff)
        put(self.side, \.changes, data)
        self.text("changes.commit", doc.commitDraft, \.commit)
    }

    /// The most lines of a diff the pane shows.
    static let diffLimit = 4000

    private func diff(_ git: GitState, _ change: GitChange, scope: ChangesScope) -> SideDiffData {
        var d = SideDiffData()
        d.path = change.path
        let key = "\(scope)|\(change.path)"
        guard let text = self.doc.diffCache[key] else {
            d.state = "loading"
            let running = key + "|" + git.status.head
            if !self.diffsRunning.contains(running) {
                self.diffsRunning.insert(running)
                let doc = self.doc
                Task { @MainActor [weak self] in
                    let text = await Git.diff(git.root, change: change, base: scope == .base ? git.base : nil)
                    doc.diffCache[key] = text
                    self?.diffsRunning.remove(running)
                }
            }
            return d
        }
        if text.isEmpty {
            d.state = "binary"
            return d
        }
        d.state = "lines"
        let total = text.reduce(into: 0) { if $1 == "\n" { $0 += 1 } }
        d.lines = ChatMirror.diffLines(text, limit: Self.diffLimit)
        d.more = max(0, total - Self.diffLimit)
        return d
    }

    private func changeMenu(_ c: GitChange, scope: ChangesScope) -> [ChatMenuEntry] {
        var out: [ChatMenuEntry] = [
            .item("Open in Default Editor", "side/changes:openDefault:" + c.path),
            .item("Reveal in Finder", "side/changes:reveal:" + c.path),
            .item("Copy Path", "side/changes:copyPath:" + c.path),
        ]
        if scope == .uncommitted {
            out.append(.separator)
            out.append(.item("Commit Only This File", "side/changes:only:" + c.path))
            out.append(.item("Include All Files", "side/changes:includeAll", enabled: !self.doc.commitExcluded.isEmpty))
            out.append(.separator)
            out.append(ChatMenuEntry(kind: .item, title: "Revert File…", destructive: true, action: "side/changes:revert:" + c.path))
        }
        return out
    }

    // MARK: Plans

    private func mirrorPlans(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .plans else { return }
        let all = Array(chats.plans(doc).reversed())
        var data = SidePlansData()
        data.count = all.count
        if doc.mode != .plan {
            data.planMode = ChatButtonSpec("Switch to Plan Mode", action: "side/plans:planMode", help: "The agent explores and proposes a plan before it edits")
        }
        var rows: [SidePlanRow] = []
        if let selected = all.first(where: { $0.callID == doc.selectedPlan }) ?? all.first {
            for plan in all {
                var row = SidePlanRow()
                row.callID = plan.callID
                row.title = plan.title
                row.line = plan.date.formatted(date: .abbreviated, time: .shortened) + " · " + Self.planLine(doc, plan)
                row.status = Self.planStatus(doc, plan)
                row.selected = plan.callID == selected.callID
                row.menu = self.planMenu(chats, plan)
                rows.append(row)
            }
            data.callID = selected.callID
            data.status = Self.planStatus(doc, selected)
            data.statusLine = Self.planLine(doc, selected)
            data.markdown = selected.plan
            data.menu = self.planMenu(chats, selected)
            data.waiting = doc.plan?.callID == selected.callID
        }
        put(self.side, \.planRows, rows)
        put(self.side, \.plans, data)
    }

    static func planLine(_ doc: ChatDocument, _ plan: ChatPlan) -> String {
        if doc.plan?.callID == plan.callID { return "Waiting for approval" }
        if plan.status == "running" { return "Not answered" }
        return plan.detail ?? "Not answered"
    }

    static func planStatus(_ doc: ChatDocument, _ plan: ChatPlan) -> String {
        if doc.plan?.callID == plan.callID { return "waiting" }
        if plan.status == "running" { return "running" }
        return plan.detail?.hasPrefix("Approved") == true ? "approved" : "other"
    }

    private func planMenu(_ chats: ChatsModel, _ plan: ChatPlan) -> [ChatMenuEntry] {
        var out: [ChatMenuEntry] = []
        if chats.planFile(self.doc, plan.callID) != nil {
            out.append(.item("Open in Default App", "side/plans:openDefault:" + plan.callID))
            out.append(.item("Reveal in Finder", "side/plans:reveal:" + plan.callID))
        }
        out.append(.item("Save As…", "side/plans:saveAs:" + plan.callID))
        out.append(.item("Mention in Message", "side/plans:mention:" + plan.callID))
        return out
    }

    // MARK: The flow run

    private func mirrorFlow(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .flow, let id = doc.flowPanelRunID, let controller = chats.flowController(id) else {
            self.flowTicker?.invalidate()
            self.flowTicker = nil
            return
        }
        let r = controller.run
        var data = SideFlowData()
        data.name = r.meta.name
        data.status = r.status.rawValue
        data.statusTitle = r.status == .running ? "Running" : r.status.rawValue.capitalized
        data.statusTone = switch r.status {
        case .running: "accent"
        case .done: "success"
        case .failed: "destructive"
        case .stopped: "secondary"
        }
        let now = r.isFinished ? (r.endedAt ?? Date()) : Date()
        data.clock = Self.duration(now.timeIntervalSince(r.startedAt))
        if let c = r.estimatedCost(now: now) { data.cost = String(format: "≈ $%.2f GPU", c) }
        data.canStop = r.status == .running && !controller.readOnly
        if r.agents.isEmpty { data.empty = r.status == .running ? "Starting the first agents…" : "This run started no agents." }
        var phases = r.meta.phases
        for a in r.agents { if let p = a.phase, !phases.contains(p) { phases.append(p) } }
        for p in phases {
            let mine = r.agents.filter { $0.phase == p }
            if !mine.isEmpty { data.groups.append(self.group(p, mine, controller, finished: r.isFinished)) }
        }
        let rest = r.agents.filter { $0.phase == nil }
        if !rest.isEmpty { data.groups.append(self.group(data.groups.isEmpty ? "Agents" : "Other agents", rest, controller, finished: r.isFinished)) }
        data.logs = Array(r.logs.suffix(5))
        data.error = r.error ?? ""
        data.result = r.result ?? ""
        put(self.side, \.flow, data)
        // The clocks move on once a second while it runs.
        if r.status == .running, self.flowTicker == nil {
            self.flowTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule(.flow) }
            }
        } else if r.status != .running {
            self.flowTicker?.invalidate()
            self.flowTicker = nil
        }
    }

    private func group(_ title: String, _ agents: [FlowAgentRecord], _ controller: FlowController, finished: Bool) -> SideFlowGroup {
        var g = SideFlowGroup()
        g.title = title
        g.agents = agents.map { a in
            var s = SideFlowAgent()
            s.id = a.id
            s.label = a.label
            s.status = a.status.rawValue
            s.edit = a.mode == .edit
            let tokens = a.usage.promptTokens + a.usage.completionTokens
            if tokens > 0 {
                s.tokens = Self.tokens(tokens)
                s.tokensHelp = "\(a.usage.promptTokens) prompt + \(a.usage.completionTokens) reply tokens"
            }
            let end = a.endedAt ?? (finished ? a.startedAt : Date())
            s.duration = Self.duration(end.timeIntervalSince(a.startedAt))
            s.open = controller.expandedAgent == a.id
            if !s.open, a.status == .failed || a.status == .stopped, let e = a.error {
                s.last = e
                s.lastFailed = a.status == .failed
            } else {
                s.last = a.steps.last ?? ""
            }
            s.branch = a.branch ?? ""
            if s.open {
                s.steps = a.steps
                if let json = a.json {
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    s.output = (try? enc.encode(json)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    s.outputMono = true
                } else {
                    s.output = a.text ?? ""
                }
                s.error = a.error ?? ""
            }
            return s
        }
        return g
    }

    /// "42s", "3m 05s", "1h 02m".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m " + String(format: "%02d", s % 60) + "s" }
        return "\(s / 3600)h " + String(format: "%02d", (s % 3600) / 60) + "m"
    }

    /// "850", "12.3k", "1.2M".
    static func tokens(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        if n < 1_000_000 { return String(format: "%.1fk", Double(n) / 1000) }
        return String(format: "%.1fM", Double(n) / 1_000_000)
    }

    // MARK: The browser

    private func mirrorWeb(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .web else { return }
        let page = chats.webPage(doc)
        var data = SideWebData()
        // A name per page: a closed page's view goes with it, and the pane shows the new one.
        data.host = "web:\(UInt(bitPattern: ObjectIdentifier(page).hashValue))"
        if self.chat.host(data.host) == nil {
            self.chat.setHost(data.host, SideHosts.host(for: page, label: "Web page") { page.view })
        }
        self.keepHosts("web:", [data.host])
        data.hasURL = page.url != nil
        data.canBack = page.canGoBack
        data.canForward = page.canGoForward
        data.loading = page.loading
        data.progress = Float(page.progress)
        data.error = page.error ?? ""
        if let u = page.url { data.icon = u.isFileURL ? "doc" : u.scheme == "https" ? "lock.fill" : "globe" }
        data.addressError = self.side.web.addressError && self.addressDraft == self.reported["web.address"]
        put(self.side, \.web, data)
        if self.shownURL != .some(page.url) {
            self.shownURL = .some(page.url)
            let shown = page.url.map(WebAddress.display) ?? ""
            self.addressDraft = shown
            var t = self.side.address
            t.text = shown
            t.revision += 1
            put(self.side, \.address, t)
        }
    }

    // MARK: The terminal

    private func mirrorTerminal(_ chats: ChatsModel) {
        let doc = self.doc
        guard self.pane == .terminal else { return }
        var data = SideTerminalData()
        let active = doc.activeTerminal
        for t in doc.terminals {
            var tab = SideTerminalTab()
            tab.id = t.id.uuidString
            tab.title = t.shortTitle
            tab.help = t.title
            tab.running = t.running
            tab.active = t === active
            data.tabs.append(tab)
        }
        if let t = active {
            let name = "terminal:" + t.id.uuidString
            if self.chat.host(name) == nil || SideHosts.host(for: t) !== self.chat.host(name) {
                self.chat.setHost(name, SideHosts.host(for: t, label: "Terminal") { t.view })
            }
            data.host = name
            if !t.running { data.exited = "The shell exited" + (t.exitCode.map { " (code \($0))" } ?? "") }
            if self.terminalFocused != t.id {
                self.terminalFocused = t.id
                chats.focusTerminal(doc)
            }
        }
        self.keepHosts("terminal:", Set(doc.terminals.map { "terminal:" + $0.id.uuidString }))
        put(self.side, \.terminal, data)
    }

    /// The chat's hosts named with `prefix` that are still wanted; the others (a closed page, terminal or file) go,
    /// and their views with them.
    /// Drops the editors of files no longer open.
    private func keepCodes(_ wanted: Set<String>) {
        for name in self.codeNames where !wanted.contains(name) { self.chat.setCode(name, nil) }
        self.codeNames = wanted.filter { self.chat.code($0) != nil }
    }

    private func keepHosts(_ prefix: String, _ wanted: Set<String>) {
        let names = self.hostNames.filter { $0.hasPrefix(prefix) }
        for name in names where !wanted.contains(name) {
            self.chat.setHost(name, nil)
            self.hostNames.remove(name)
            self.previews[name] = nil
        }
        self.hostNames.formUnion(wanted.filter { self.chat.host($0) != nil })
    }
}

/// One native view host per model object (a buffer's editor, a web page, a terminal), kept while the object lives, so
/// a chat's surface made again (a chat switched back to) shows the same view without making it again.
@MainActor
enum SideHosts {
    private final class Entry {
        weak var object: AnyObject?
        let host: NativeViewHost
        init(_ object: AnyObject, _ host: NativeViewHost) {
            self.object = object
            self.host = host
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    static func host(for object: AnyObject) -> NativeViewHost? { self.entries[ObjectIdentifier(object)]?.host }

    static func host(for object: AnyObject, label: String, view: @escaping @MainActor () -> NSView) -> NativeViewHost {
        let key = ObjectIdentifier(object)
        if let e = self.entries[key], e.object === object { return e.host }
        self.entries = self.entries.filter { $0.value.object != nil }
        let host = NativeViewHost(view(), label: label, scrolling: .view)
        self.entries[key] = Entry(object, host)
        return host
    }
}
