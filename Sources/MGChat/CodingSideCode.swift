import AppKit
import Foundation
import MetalGraphicsLib

/// One replacement in a file's text: UTF-16 units of the text it applies to.
public struct SideCodeChange: Equatable, Sendable {
    public var range: Range<Int>
    public var text: String
    public init(_ range: Range<Int>, _ text: String) {
        self.range = range
        self.text = text
    }
}

/// What the editor tells main after a frame that changed it.
public struct SideCodeStatus: Equatable, Sendable {
    /// The primary selection, in the document.
    public var selection: Range<Int> = 0 ..< 0
    public var canUndo = false
    public init() {}
}

/// How the editor shows a file: from the buffer, through the mirror.
public struct SideCodeSettings: Equatable, Sendable {
    public var editable = true
    /// Soft wrap (Markdown, plain text).
    public var wraps = false
    /// A language: brackets are matched.
    public var code = false
    public var indentUnit = "    "
    /// The project-relative path ("" outside a project): the menu's Copy Path and Lines.
    public var path = ""
    /// Reply (⌘L) and the menu's Reply to Lines are offered.
    public var replies = false
    public init() {}
}

/// What the window's document holds, for `code.inspect`.
public struct SideCodeDocumentInfo: Equatable, Sendable {
    public var length = 0
    public var lines = 0
    /// The buffer's revision the document is at, and its own edits main hasn't taken yet.
    public var revision = 0
    public var pending = 0
    public var selection: Range<Int> = 0 ..< 0
    public var canUndo = false
    /// Lines with syntax tokens stored, and the ranges that fold.
    public var styledLines = 0
    public var folds = 0
    /// The editor's menu for the selection (Reply to Lines, Copy Path and Lines).
    public var menu: [String] = []
    public var text: String?
}

/// A file's text between main, which owns it (`FileBuffer`: saving, merging with the disk, the agent's reads), and the
/// window thread whose `TextDocument` shows and edits it. Main's text is the truth, with a revision that moves with
/// every change; the document follows it:
///
/// - The user's edits go to main with the revision they were made on (the one the document last took plus those of
///   its own still on their way). Main takes one that is still current and acknowledges it; one made while main
///   changed the text is refused, and the document is reset to main's text, its caret kept by line and column.
/// - Main's own edits (`code.edit`) come with the revision they were made on, and are taken while the document has
///   nothing of its own on the way; otherwise the reset that the refused edit brings carries them. A `code.edit` is
///   one step the editor can undo; a reload or a merge resets the text.
/// - A reset moves the epoch: edits the document sent before it are dropped without another reset.
/// - Syntax tokens (tree-sitter, parsed on main's text off main) are taken when they are of the revision the document
///   is at, and only the lines whose tokens changed are reshaped (`TextDocument.setTokens`).
///
/// Main's side is called on main only; the document, the editor and what they hold are touched only on the thread of
/// the window that showed the file first. Messages from main are queued under a lock and drained there, in order.
public final class SideCodeSync: TextDocumentListener, @unchecked Sendable {
    private enum Message {
        case ack(Int)
        case edit(base: Int, SideCodeChange, undoable: Bool)
        case reset(String, revision: Int, epoch: Int)
        case tokens(revision: Int, [DocumentToken], folds: [Range<Int>])
        case reveal(ClosedRange<Int>)
        case settings(SideCodeSettings)
    }

    // Under the lock.
    private let lock = NSLock()
    private var mailbox: [Message] = []
    private var executor: ThreadExecutor?
    private var drainPosted = false
    private var hasDocument = false
    private var snapshot: (text: String, revision: Int)
    private var epochAtMain = 0
    private var tokensBefore: (revision: Int, tokens: [DocumentToken], folds: [Range<Int>])?
    private var revealBefore: ClosedRange<Int>?
    private var settingsBefore = SideCodeSettings()

    // Main's handlers, set by the app's bridge.
    /// Takes the user's edit made on revision `base`; returns the revision it is at after, nil when it refused.
    public var takeEdit: (@MainActor (_ base: Int, _ changes: [SideCodeChange]) -> Int?)?
    /// The text now and its revision, for a reset.
    public var currentText: (@MainActor () -> (text: String, revision: Int))?
    public var onStatus: (@MainActor (SideCodeStatus) -> Void)?
    /// ⌘L or the menu's Reply to Lines.
    public var onReply: (@MainActor () -> Void)?

    // The window's.
    private var document: TextDocument?
    private var view: SideCodeView?
    private var synced = 0
    private var pending = 0
    private var epoch = 0
    private var applyingMain = false
    private var waitingTokens: (revision: Int, tokens: [DocumentToken], folds: [Range<Int>])?
    private var styledLines = 0
    private var foldCount = 0
    private var lastStatus: SideCodeStatus?

    public init(text: String, revision: Int) {
        self.snapshot = (text, revision)
    }

    // MARK: Main

    /// Main changed `change.range` of its text at revision `base`, which is now at `base + 1`.
    @MainActor public func edited(base: Int, _ change: SideCodeChange, undoable: Bool) {
        // Before a window shows the file, its document will start from the text as it is then.
        let current = self.isShown ? nil : self.currentText?()
        self.post(.edit(base: base, change, undoable: undoable), snapshot: current)
    }

    /// Main's text changed wholesale (read again, merged, the disk's taken), or refused an edit: the document is set
    /// to it.
    @MainActor public func reset() {
        guard let (text, revision) = self.currentText?() else { return }
        let epoch = self.lock.withLock { () -> Int in
            self.epochAtMain += 1
            return self.epochAtMain
        }
        self.post(.reset(text, revision: revision, epoch: epoch), snapshot: (text, revision))
    }

    @MainActor public func setTokens(_ tokens: [DocumentToken], folds: [Range<Int>], revision: Int) {
        self.post(.tokens(revision: revision, tokens, folds: folds))
    }

    /// Selects lines `lines` (from 1) and centres them, once the editor shows the file.
    @MainActor public func reveal(lines: ClosedRange<Int>) {
        self.post(.reveal(lines))
    }

    @MainActor public func setSettings(_ settings: SideCodeSettings) {
        self.post(.settings(settings))
    }

    /// Whether a window has made the document.
    public var isShown: Bool { self.lock.withLock { self.hasDocument } }

    /// What the window's document holds, read on its thread; nil while no window shows the file.
    public func read(text: Bool = false) async -> SideCodeDocumentInfo? {
        guard let executor = self.lock.withLock({ self.hasDocument ? self.executor : nil }) else { return nil }
        return await withCheckedContinuation { continuation in
            executor.post { [self] in continuation.resume(returning: self.info(text: text)) }
        }
    }

    /// Queues `message` for the window's document, or, before there is one, keeps what the document will start from.
    // MARK: Checks

    /// Makes the document and its editor on the calling thread, for a check with no window (a buffer of its own in a
    /// smoke run): it is then that thread's.
    public func openEditorHere() {
        _ = self.editorView()
    }

    /// Types `text` over `range` (the selection when nil) on the document's thread, as keys would: through the editor's
    /// commands, recorded for undo, and sent to main like typing. False while no editor shows the file.
    /// `then` runs on that thread right after, before main has heard of the edit: a race made on purpose.
    public func typeForCheck(_ text: String, over range: Range<Int>? = nil, then: (() -> Void)? = nil) async -> Bool {
        await self.onEditor { view in
            if let range { view.editor.select(range, reveal: .none) }
            let typed = view.editor.perform(text.isEmpty ? .deleteSelection : .insertText(text))
            then?()
            return typed
        } ?? false
    }

    /// Selects `range` in the editor, as a drag would (main hears of it as the editor's selection).
    public func selectForCheck(_ range: Range<Int>) async {
        _ = await self.onEditor { view in
            view.editor.select(range, reveal: .minimal)
            self.reportStatus()
            return true
        }
    }

    /// Undoes in the editor, as ⌘Z does.
    public func undoForCheck() async -> Bool {
        await self.onEditor { view in view.editor.perform(.undo) } ?? false
    }

    private func onEditor<T: Sendable>(_ body: @escaping (SideCodeView) -> T) async -> T? {
        guard let executor = self.lock.withLock({ self.hasDocument ? self.executor : nil }) else { return nil }
        return await withCheckedContinuation { continuation in
            executor.post { [self] in continuation.resume(returning: self.view.map(body)) }
        }
    }

    private func post(_ message: Message, snapshot: (text: String, revision: Int)? = nil) {
        let target: ThreadExecutor? = self.lock.withLock {
            guard self.hasDocument else {
                switch message {
                case .edit, .reset, .ack: if let snapshot { self.snapshot = snapshot }
                case let .tokens(revision, tokens, folds): self.tokensBefore = (revision, tokens, folds)
                case let .reveal(lines): self.revealBefore = lines
                case let .settings(settings): self.settingsBefore = settings
                }
                return nil
            }
            self.mailbox.append(message)
            guard !self.drainPosted else { return nil }
            self.drainPosted = true
            return self.executor
        }
        target?.post { [self] in self.drain() }
    }

    /// An edit from the window, on main: taken or refused.
    @MainActor private func receive(epoch: Int, base: Int, _ changes: [SideCodeChange]) {
        guard epoch == self.lock.withLock({ self.epochAtMain }) else { return }
        if let revision = self.takeEdit?(base, changes) {
            self.post(.ack(revision))
        } else {
            self.reset()
        }
    }

    // MARK: The window

    /// The editor of this file, made on the calling (window) thread the first time.
    func editorView() -> SideCodeView {
        if let view { return view }
        let document = self.makeDocument()
        let view = SideCodeView(sync: self, document: document)
        self.view = view
        let (settings, reveal) = self.lock.withLock { (self.settingsBefore, self.revealBefore) }
        view.apply(settings)
        if let reveal { view.reveal(lines: reveal) }
        self.applyWaitingTokens()
        return view
    }

    /// The document, made from main's text the first time; from then on main's changes come as messages.
    func makeDocument() -> TextDocument {
        if let document { return document }
        let (snapshot, epoch, tokens) = self.lock.withLock { () -> ((text: String, revision: Int), Int, (revision: Int, tokens: [DocumentToken], folds: [Range<Int>])?) in
            self.hasDocument = true
            self.executor = ThreadState.current.executor
            return (self.snapshot, self.epochAtMain, self.tokensBefore)
        }
        let document = TextDocument(snapshot.text)
        self.document = document
        self.synced = snapshot.revision
        self.epoch = epoch
        self.waitingTokens = tokens
        document.addListener(self)
        return document
    }

    private func drain() {
        let messages = self.lock.withLock { () -> [Message] in
            self.drainPosted = false
            defer { self.mailbox.removeAll(keepingCapacity: true) }
            return self.mailbox
        }
        guard let document else { return }
        for message in messages {
            switch message {
            case let .ack(revision):
                self.pending = max(self.pending - 1, 0)
                self.synced = revision
            case let .edit(base, change, undoable):
                // With edits of its own on the way, the document's next word from main is a reset.
                guard self.pending == 0, self.synced == base else { continue }
                self.applyingMain = true
                let changes = ChangeSet(TextChange(range: change.range, with: change.text))
                // The user's, from code: a step the editor can undo. Refused (read-only by now), it is main's all the same.
                if !undoable || self.view?.editor.state.apply(EditorTransaction(changes: changes, origin: .user)) != true {
                    document.apply(changes, origin: .program)
                }
                self.applyingMain = false
                self.synced = base + 1
            case let .reset(text, revision, epoch):
                self.epoch = epoch
                self.pending = 0
                self.synced = revision
                self.applyingMain = true
                self.setText(text, document)
                self.applyingMain = false
            case let .tokens(revision, tokens, folds):
                self.waitingTokens = (revision, tokens, folds)
            case let .reveal(lines):
                self.view?.reveal(lines: lines)
            case let .settings(settings):
                self.view?.apply(settings)
            }
            self.applyWaitingTokens()
        }
        self.reportStatus()
    }

    /// The parse the document is at, applied: only the lines whose tokens changed are reshaped.
    private func applyWaitingTokens() {
        guard let document, let waiting = self.waitingTokens, self.pending == 0, self.synced == waiting.revision else { return }
        self.waitingTokens = nil
        document.setTokens(waiting.tokens)
        self.styledLines = (0 ..< document.lineCount).reduce(0) { $0 + (document.spans(ofLine: $1).isEmpty ? 0 : 1) }
        self.foldCount = waiting.folds.count
        self.view?.setFolds(waiting.folds)
    }

    /// Main's text in place of the document's: only what differs is replaced (a reload of a few lines restyles and
    /// reshapes those), and the caret stays on its line and column.
    private func setText(_ text: String, _ document: TextDocument) {
        let new = Array(text.utf16)
        let oldLength = document.length
        var prefix = 0
        let limit = min(new.count, oldLength)
        document.withUTF16(in: 0 ..< oldLength) { old in
            while prefix < limit && old[prefix] == new[prefix] { prefix += 1 }
        }
        var suffix = 0
        document.withUTF16(in: 0 ..< oldLength) { old in
            while suffix < limit - prefix && old[oldLength - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        }
        guard prefix != oldLength || prefix != new.count else { return }
        let caret = min(max(self.view?.editor.state.selection.primary.head ?? 0, 0), oldLength)
        let position = document.position(of: caret)
        let replacement = String(decoding: new[prefix ..< new.count - suffix], as: UTF16.self)
        document.replace(prefix ..< oldLength - suffix, with: replacement)
        if let editor = self.view?.editor {
            editor.state.setSelection(.caret(document.offset(line: position.line, column: position.column)))
        }
    }

    public func document(_ document: TextDocument, didApply changes: ChangeSet, origin: EditOrigin) {
        guard !self.applyingMain else { return }
        // The user's: to main, on the revision main would be at once it has taken those still on their way.
        let list = changes.changes.map { SideCodeChange($0.range, String(decoding: $0.text, as: UTF16.self)) }
        let base = self.synced + self.pending
        self.pending += 1
        let epoch = self.epoch
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { self.receive(epoch: epoch, base: base, list) }
        }
    }

    /// Tells main the selection and whether undo can, when they changed.
    func reportStatus() {
        guard let editor = self.view?.editor else { return }
        var status = SideCodeStatus()
        status.selection = editor.state.selection.primary.range
        status.canUndo = editor.state.canUndo
        guard status != self.lastStatus else { return }
        self.lastStatus = status
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { self.onStatus?(status) }
        }
    }

    func askReply() {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { self.onReply?() }
        }
    }

    private func info(text: Bool) -> SideCodeDocumentInfo {
        var info = SideCodeDocumentInfo()
        guard let document else { return info }
        info.length = document.length
        info.lines = document.lineCount
        info.revision = self.synced
        info.pending = self.pending
        info.styledLines = self.styledLines
        info.folds = self.foldCount
        if let view = self.view {
            info.selection = view.editor.state.selection.primary.range
            info.canUndo = view.editor.state.canUndo
            info.menu = view.menuEntries().map(\.title)
        }
        if text { info.text = document.string }
        return info
    }
}

/// The code editor of one file: the library's `TextEditor` on the file's document, with line numbers, folding,
/// brackets matched in code, the find bar over it (⌘F; ⌘G and ⇧⌘G the next and previous match; Esc closes it),
/// Reply (⌘L) and a menu with Reply to Lines and Copy Path and Lines. Kept by its file's `SideCodeSync`, so its
/// history and its place survive the pane being rebuilt.
final class SideCodeView: SingleChildElement {
    let editor: TextEditor
    let controller = EditorController()
    private unowned let sync: SideCodeSync
    private let findSlot = ChatSlot()
    private var findBar: FindBar?
    private var query = ""
    private var replacement = ""
    private var options = TextSearchOptions()
    private var settings: SideCodeSettings?
    private var pendingReveal: ClosedRange<Int>?
    private weak var context: UIContext?
    /// The holder it is in.
    weak var holder: SideCodeHolder?

    init(sync: SideCodeSync, document: TextDocument) {
        self.sync = sync
        let editor = TextEditor(document: document)
        editor.label = "Editor"
        self.editor = editor
        super.init()
        _ = editor.controller(self.controller)
        editor.onSelectionChange = { [weak self] _ in self?.sync.reportStatus() }
        editor.onSearchChange = { [weak self] current, count in self?.showMatches(current, count) }
        editor.onCommand = { [weak self] command in self?.command(command) ?? false }
        let body = VStack(spacing: 0) {
            self.findSlot
            editor
                .lineNumbers(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contextMenu { [weak self] in self?.menuItems() ?? [] }
        }
        .onKeyPress(phases: .down) { [weak self] press in self?.key(press) ?? .ignored }
        self.child = body.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override func mount(_ context: UIContext) {
        self.context = context
    }

    override func onMount(_ context: UIContext) {
        context.afterLayout { [weak self] in
            guard let self, let lines = self.pendingReveal else { return }
            self.pendingReveal = nil
            self.reveal(lines: lines)
        }
    }

    override func unmount(_ context: UIContext) {
        self.context = nil
    }

    func apply(_ settings: SideCodeSettings) {
        guard settings != self.settings else { return }
        self.settings = settings
        if let context = self.context {
            self.editor.setIsEditable(settings.editable, context)
            self.editor.setLineWrapping(settings.wraps ? .soft : .none, context)
            self.editor.setMatchesBrackets(settings.code, context)
        } else {
            _ = self.editor.editable(settings.editable).lineWrapping(settings.wraps ? .soft : .none).bracketMatching(settings.code)
        }
        self.editor.state.indentUnit = settings.indentUnit
    }

    func setFolds(_ folds: [Range<Int>]) {
        if let context = self.context {
            self.editor.setFoldingRanges(folds, context)
        } else {
            _ = self.editor.foldingRanges(folds)
        }
    }

    /// Selects lines (from 1) and centres them; before the editor is laid out, once it is.
    func reveal(lines: ClosedRange<Int>) {
        let document = self.editor.document
        let first = min(max(lines.lowerBound - 1, 0), document.lineCount - 1)
        let last = min(max(lines.upperBound - 1, first), document.lineCount - 1)
        let range = document.lineStart(first) ..< document.lineRange(last).upperBound
        // Selected now; centred once laid out.
        self.editor.select(range, reveal: self.mounted ? .center : .none)
        if !self.mounted { self.pendingReveal = lines }
        self.sync.reportStatus()
    }

    // MARK: Keys

    private func key(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .escape && self.findBar != nil {
            self.closeFind()
            return .handled
        }
        guard press.modifiers.contains(.command), !press.modifiers.contains(.option), !press.modifiers.contains(.control)
        else { return .ignored }
        switch press.key {
        case "f":
            self.openFind()
        case "g":
            if self.findBar == nil { self.openFind() }
            _ = self.controller.findNext(forward: !press.modifiers.contains(.shift))
        case "l":
            guard self.settings?.replies == true else { return .ignored }
            self.sync.askReply()
        default:
            return .ignored
        }
        return .handled
    }

    /// Escape in the text closes the find bar.
    private func command(_ command: EditorCommand) -> Bool {
        guard command == .cancel, self.findBar != nil, self.editor.state.selection.ranges.count == 1 else { return false }
        self.closeFind()
        return true
    }

    // MARK: Find

    private func openFind() {
        guard let context = self.context else { return }
        let selected = self.editor.state.selectedText
        if !selected.isEmpty && !selected.contains("\n") { self.query = selected }
        if let bar = self.findBar {
            bar.setQuery(self.query, context)
            bar.setFocused(true, context)
        } else {
            let bar = FindBar(
                query: self.query, replacement: self.replacement, caseSensitive: self.options.caseSensitive,
                wholeWord: self.options.wholeWord, regex: self.options.regex, showReplace: self.settings?.editable ?? false,
                focused: true,
                onQueryChange: { [weak self] text in self?.setQuery(text) },
                onReplacementChange: { [weak self] text in
                    self?.replacement = text
                    if let self, let context = self.context { self.findBar?.setReplacement(text, context) }
                },
                onCaseSensitiveChange: { [weak self] on in self?.setOptions { $0.caseSensitive = on } },
                onWholeWordChange: { [weak self] on in self?.setOptions { $0.wholeWord = on } },
                onRegexChange: { [weak self] on in self?.setOptions { $0.regex = on } },
                onNext: { [weak self] in _ = self?.controller.findNext() },
                onPrevious: { [weak self] in _ = self?.controller.findNext(forward: false) },
                onReplace: { [weak self] in if let self { _ = self.controller.replaceCurrent(with: self.replacement) } },
                onReplaceAll: { [weak self] in if let self { _ = self.controller.replaceAll(with: self.replacement) } },
                onDone: { [weak self] in self?.closeFind() }
            )
            self.findBar = bar
            self.findSlot.set([bar], context)
        }
        self.editor.setSearchOptions(self.options, context)
        self.editor.setSearchQuery(self.query, context)
    }

    private func setQuery(_ text: String) {
        guard let context = self.context else { return }
        self.query = text
        self.findBar?.setQuery(text, context)
        self.editor.setSearchQuery(text, context)
    }

    private func setOptions(_ change: (inout TextSearchOptions) -> Void) {
        guard let context = self.context, let bar = self.findBar else { return }
        change(&self.options)
        bar.setCaseSensitive(self.options.caseSensitive, context)
        bar.setWholeWord(self.options.wholeWord, context)
        bar.setRegex(self.options.regex, context)
        self.editor.setSearchOptions(self.options, context)
    }

    private func closeFind() {
        guard let context = self.context else { return }
        self.findBar = nil
        self.findSlot.set([], context)
        self.editor.setSearchQuery(nil, context)
        self.controller.focus()
    }

    private func showMatches(_ current: Int, _ count: Int) {
        guard let context = self.context, let bar = self.findBar else { return }
        let text = count == 0
            ? (self.query.isEmpty ? "" : "No matches")
            : (current > 0 ? "\(current) of \(count)" : (count == 1 ? "1 match" : "\(count) matches"))
        bar.setCount(text, context)
    }

    // MARK: The menu

    /// The lines a reply would quote: the selection's (one ending at a line's start leaves that line out), else the
    /// caret's; from 1.
    var replyLines: ClosedRange<Int> {
        let document = self.editor.document
        let range = self.editor.state.selection.primary.range
        let first = document.line(containing: range.lowerBound)
        var last = document.line(containing: range.upperBound)
        if last > first, range.upperBound == document.lineStart(last) { last -= 1 }
        return first + 1 ... last + 1
    }

    /// The menu's items for the selection, by title.
    func menuEntries() -> [(title: String, action: () -> Void)] {
        guard let settings else { return [] }
        let lines = self.replyLines
        let label = lines.count > 1 ? "Lines \(lines.lowerBound)–\(lines.upperBound)" : "Line \(lines.lowerBound)"
        var items: [(title: String, action: () -> Void)] = []
        if settings.replies {
            items.append(("Reply to \(label)", { [weak self] in self?.sync.askReply() }))
        }
        if !settings.path.isEmpty {
            let ref = settings.path + ":" + (lines.count > 1 ? "\(lines.lowerBound)-\(lines.upperBound)" : "\(lines.lowerBound)")
            items.append(("Copy Path and \(label)", { Pasteboard.write(ref) }))
        }
        return items
    }

    private func menuItems() -> [UIElement] {
        self.menuEntries().map { entry in MenuItem(entry.title) { entry.action() } }
    }
}

/// Where a file's editor shows: the pane under the tree or the expanded editor in place of the transcript. An editor is
/// one element, so it is in one holder at a time: a holder showing it takes it from the one that had it.
final class SideCodeHolder: SingleChildElement {
    private let slot = ChatSlot()
    private var wanted: SideCodeView?
    private weak var context: UIContext?

    override init() {
        super.init()
        self.child = self.slot.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func show(_ view: SideCodeView?) {
        if self.wanted !== view, let old = self.wanted, old.holder === self {
            old.holder = nil
            self.slot.set([], self.context)
        }
        self.wanted = view
        if self.mounted { self.attach() }
    }

    override func mount(_ context: UIContext) {
        self.context = context
    }

    override func onMount(_ context: UIContext) {
        self.attach()
    }

    override func unmount(_ context: UIContext) {
        self.context = nil
    }

    private func attach() {
        guard let view = self.wanted, view.holder !== self else { return }
        if let other = view.holder { other.release(view) }
        view.holder = self
        self.slot.set([view], self.context)
    }

    private func release(_ view: SideCodeView) {
        guard self.slot.current.contains(where: { $0 === view }) else { return }
        self.slot.set([], self.context)
    }
}
