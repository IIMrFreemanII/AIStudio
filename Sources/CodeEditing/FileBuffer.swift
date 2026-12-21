import Foundation
import Observation

/// A change main made to a buffer's text (a reload, a merge, the agent's `code.edit`), for the editor that shows it.
package enum FileBufferChange: Equatable, Sendable {
    /// `range` of the text at revision `base` became `text`; the buffer is now at `base + 1`. An `undoable` one is the
    /// user's, made from code: one step the editor can undo.
    case replaced(range: NSRange, text: String, base: Int, undoable: Bool)
    /// The whole text changed (read again, merged, the disk's taken).
    case reset
}

/// A file's syntax colours and what folds, from a parse of the text at `revision`.
package struct FileHighlights: Sendable {
    package var revision: Int
    package var spans: [HighlightSpan]
    package var folds: [Range<Int>]
}

/// A file open in the code editor: its text, its state against the disk, autosave and a watcher that reconciles
/// changes made elsewhere (reload, three-way merge, conflict, deleted). Read-only buffers never write.
///
/// The text lives here, on main: saving, merging, the agent's reads and the smoke checks read it at once. The editor
/// that shows it keeps a copy (MetalGraphics' `TextDocument`, on its window's thread) in step by revisions: its user's
/// edits come in through `applyEditorEdit` with the revision they were made on, and main's own changes go out through
/// `onTextChange` (`SideCodeBridge` in the app). Lines end in `\n` here; the file's own ending is put back when it is
/// written.
@MainActor @Observable
package final class FileBuffer {
    package enum State: Equatable { case clean, dirty, conflict(disk: String), deleted }

    package let url: URL
    /// Project-relative path; nil for a file outside a project (an attachment).
    package let relPath: String?
    package private(set) var editable: Bool
    package private(set) var mode: EditorMode = .editable
    package private(set) var language: CodeLanguage?
    package private(set) var state: State = .clean
    package private(set) var loaded = false
    package private(set) var loadError: String?
    /// A short-lived notice ("Reloaded — changed on disk."), cleared after 2.5 s.
    package private(set) var note: String?
    package var isDirty: Bool {
        switch state {
        case .dirty, .conflict: true
        default: false
        }
    }

    /// Counts every change to the text (typing, undo, a reload): what the editor's copy is kept in step by, and what a
    /// view of the text follows.
    package private(set) var revision = 0
    /// The text wraps (Markdown, plain text, a line too long to lay out unwrapped).
    package private(set) var wraps = false
    /// What Tab inserts: the file's own indentation.
    package private(set) var indentUnit = "    "
    /// What the editor reports: its selection (UTF-16) and whether it can undo.
    package private(set) var selection = NSRange(location: 0, length: 0)
    package private(set) var canUndo = false
    /// The lines last asked to be shown, before or after the load; `revealSerial` moves with each ask.
    @ObservationIgnored package private(set) var revealLines: ClosedRange<Int>?
    @ObservationIgnored package private(set) var revealSerial = 0
    /// The latest parse's colours and folds (nil before the first, and for a file with no language).
    @ObservationIgnored package private(set) var highlights: FileHighlights?

    /// The user typed (the owner pins a transient tab).
    @ObservationIgnored package var onEdited: (() -> Void)?
    /// Written to disk (the owner refreshes git).
    @ObservationIgnored package var onSaved: (() -> Void)?
    /// The user asked to reply with lines (⌘L, the header's Reply, the editor's menu).
    @ObservationIgnored package var onReply: ((NSRange) -> Void)?
    /// Main changed the text (not the editor's own edits, which it has already).
    @ObservationIgnored package var onTextChange: ((FileBufferChange) -> Void)?
    /// A parse finished.
    @ObservationIgnored package var onHighlights: ((FileHighlights) -> Void)?
    /// Lines were asked to be shown.
    @ObservationIgnored package var onReveal: ((ClosedRange<Int>) -> Void)?

    @ObservationIgnored private let storage = NSMutableString()
    @ObservationIgnored private var lineEnding = "\n"
    @ObservationIgnored private let wantsEditable: Bool
    @ObservationIgnored private let watches: Bool
    @ObservationIgnored private var base: FileSnapshot?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var autosave: Task<Void, Never>?
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var highlighter: SyntaxHighlighter?
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    package init(url: URL, relPath: String?, editable: Bool, watch: Bool) {
        self.url = url
        self.relPath = relPath
        self.wantsEditable = editable
        self.editable = editable
        self.watches = watch
    }

    /// The whole text, `\n` line endings. O(length): a copy.
    package var text: String { storage as String }
    /// Its length in UTF-16 units, without a copy.
    package var length: Int { storage.length }

    // MARK: loading

    private struct Loaded: Sendable {
        var mode: EditorMode
        var text: String
        var stamp: FileStamp?
    }

    package func load() async {
        if let loadTask { await loadTask.value; return }
        let task = Task { [self] in
            let result = await Self.read(url)
            guard let result else {
                loadError = "Couldn't read the file."
                loaded = true
                return
            }
            apply(result, first: true)
        }
        loadTask = task
        await task.value
    }

    private nonisolated static func read(_ url: URL) async -> Loaded? {
        await Task.detached { () -> Loaded? in
            let stamp = FileStamp.of(url)
            guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? h.close() }
            let head = (try? h.read(upToCount: EditorLimits.editableBytes + 1)) ?? Data()
            let size = stamp?.size ?? head.count
            let mode = EditorLimits.mode(head: head, size: size)
            switch mode {
            case .binary:
                return Loaded(mode: mode, text: "", stamp: stamp)
            case .partial:
                return Loaded(mode: mode, text: String(decoding: head.prefix(EditorLimits.editableBytes), as: UTF8.self), stamp: stamp)
            case .readOnly:
                var data = head
                if head.count > EditorLimits.editableBytes, let rest = try? h.readToEnd() { data.append(rest) }
                return Loaded(mode: mode, text: String(decoding: data, as: UTF8.self), stamp: stamp)
            case .editable, .plainEditable:
                return Loaded(mode: mode, text: String(decoding: head, as: UTF8.self), stamp: stamp)
            }
        }.value
    }

    /// Takes a read's result: the first load sets everything up; a read-only buffer's later reads replace the text.
    private func apply(_ r: Loaded, first: Bool) {
        mode = r.mode
        if case .binary = r.mode {
            loadError = "Not a text file."
            editable = false
            loaded = true
            return
        }
        let canEdit: Bool
        switch r.mode {
        case .editable, .plainEditable: canEdit = wantsEditable
        default: canEdit = false
        }
        editable = canEdit
        let (text, ending) = Self.normalized(r.text)
        if first { lineEnding = ending }
        language = r.mode == .editable ? CodeLanguage.detect(path: url.path, firstLine: firstLine(of: text)) : nil
        let ext = url.pathExtension.lowercased()
        wraps = language == .markdown || r.mode == .plainEditable || (language == nil && (ext == "txt" || ext.isEmpty))
        if first {
            indentUnit = Indentation.detect(text).unit
            storage.setString(text)
            revision += 1
        } else {
            replaceText(text)
        }
        if let stamp = r.stamp { base = FileSnapshot(stamp: stamp, text: text) }
        state = .clean
        if first {
            if let language { highlighter = SyntaxHighlighter(language: language) }
            highlight(immediately: true)
            if watches && canEdit { startWatcher() }
            if canEdit { observeResign() }
            loaded = true
        }
    }

    private func firstLine(of text: String) -> String? {
        text.prefix(200).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
    }

    /// The text with `\n` line endings, as the editor's document keeps it, and the ending it had (`\r\n`, `\r`, `\n`).
    package nonisolated static func normalized(_ text: String) -> (String, String) {
        guard text.utf8.contains(13) else { return (text, "\n") }
        let ending = text.contains("\r\n") ? "\r\n" : "\r"
        return (text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"), ending)
    }

    // MARK: text replacement

    /// Replaces the whole text (a reload, a merge, the disk's taken): the editor's copy follows, keeping its caret's line.
    private func replaceText(_ new: String) {
        guard !storage.isEqual(to: new) else { return }
        storage.setString(new)
        revision += 1
        onTextChange?(.reset)
        highlight(immediately: true)
    }

    // MARK: reveal

    /// Selects the lines and scrolls them to the centre (once the editor shows the file).
    package func reveal(lines: ClosedRange<Int>) {
        revealLines = lines
        revealSerial += 1
        onReveal?(lines)
    }

    // MARK: the editor

    /// An edit the editor's user made (typing, undo, a paste) on the text at revision `base`: taken when the buffer is
    /// still at it, refused otherwise (main's text wins, and the editor is set to it). The ranges are of the text before
    /// the edit and don't overlap.
    package func applyEditorEdit(base: Int, _ changes: [(range: NSRange, text: String)]) -> Bool {
        guard base == revision, editable, loaded else { return false }
        let length = storage.length
        for change in changes where NSMaxRange(change.range) > length { return false }
        for change in changes.sorted(by: { $0.range.location > $1.range.location }) {
            storage.replaceCharacters(in: change.range, with: change.text)
        }
        revision += 1
        userEdited()
        return true
    }

    /// What the editor reports after a frame that changed it.
    package func editorReported(selection: NSRange, canUndo: Bool) {
        if self.selection != selection { self.selection = selection }
        if self.canUndo != canUndo { self.canUndo = canUndo }
    }

    /// Replaces `range` with `text` as typing does: one step the editor can undo, the tab kept, autosaved (`code.edit`).
    @discardableResult
    package func edit(replacing range: NSRange, with text: String) -> Bool {
        guard editable, loaded, NSMaxRange(range) <= storage.length else { return false }
        let base = revision
        let text = Self.normalized(text).0
        storage.replaceCharacters(in: range, with: text)
        revision += 1
        selection = NSRange(location: range.location + (text as NSString).length, length: 0)
        onTextChange?(.replaced(range: range, text: text, base: base, undoable: true))
        userEdited()
        return true
    }

    /// Replies with the selection's lines (the caret's line when nothing is selected).
    package func reply() {
        onReply?(selection)
    }

    /// The buffer's language's name ("swift", "markdown"…), nil for plain text.
    package var languageName: String? { language?.rawValue }

    private func userEdited() {
        if state == .clean { state = .dirty }
        onEdited?()
        highlight()
        autosave?.cancel()
        autosave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    // MARK: highlighting

    /// Parses the text again after a short pause in typing (at once after a load or a replaced text), off main. The
    /// result is kept, and handed on when the text hasn't moved since.
    private func highlight(immediately: Bool = false) {
        guard let highlighter else { return }
        highlightTask?.cancel()
        let revision = revision
        highlightTask = Task { [weak self] in
            if !immediately { try? await Task.sleep(nanoseconds: 150_000_000) }
            guard !Task.isCancelled, let self, revision == self.revision else { return }
            let parsed = await Self.parse(self.text, highlighter)
            guard !Task.isCancelled, revision == self.revision else { return }
            let result = FileHighlights(revision: revision, spans: parsed.spans, folds: parsed.folds)
            self.highlights = result
            self.onHighlights?(result)
        }
    }

    private nonisolated static func parse(_ text: String, _ highlighter: SyntaxHighlighter) async
        -> (spans: [HighlightSpan], folds: [Range<Int>]) {
        await highlighter.update(text: text)
        let spans = await highlighter.spans(in: NSRange(location: 0, length: (text as NSString).length))
        let skip = spans.filter { $0.token == .string || $0.token == .comment }.map(\.range)
        return (spans, CodeFolding.ranges(text, skip: skip))
    }

    // MARK: saving

    private func observeResign() {
        observers.append(NotificationCenter.default.addObserver(
            // NSApplication.willResignActiveNotification, by name: this module is UI-free.
            forName: Notification.Name("NSApplicationWillResignActiveNotification"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        })
    }

    /// Writes the buffer now when it has unsaved edits (not while in conflict or after a delete).
    package func save() {
        guard editable, state == .dirty, let base else { return }
        if !FileSync.canSave(base: base, diskStamp: FileStamp.of(url)) { checkDisk(); return }
        let t = text
        do { try write(t) } catch {
            show("Couldn't save: \(error.localizedDescription)")
            return
        }
        guard let stamp = FileStamp.of(url) else { return }
        self.base = FileSnapshot(stamp: stamp, text: t)
        if storage.isEqual(to: t) { state = .clean }
        onSaved?()
    }

    /// In place (keeps the inode, permissions and extended attributes), with the file's own line endings; creates the
    /// file when it is missing.
    private func write(_ t: String) throws {
        let data = Data((lineEnding == "\n" ? t : t.replacingOccurrences(of: "\n", with: lineEnding)).utf8)
        if FileManager.default.fileExists(atPath: url.path) {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.truncate(atOffset: 0)
            try h.write(contentsOf: data)
            try h.synchronize()
        } else {
            try data.write(to: url)
        }
    }

    // MARK: the disk

    private func readDiskText() -> String? {
        guard let data = try? Data(contentsOf: url), data.count <= EditorLimits.editableBytes,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return Self.normalized(text).0
    }

    /// Compares with the disk and acts (watcher events, owners on app activation).
    package func checkDisk() {
        guard loaded, editable, let base else { return }
        let stamp = FileStamp.of(url)
        if let stamp, stamp == base.stamp { return }
        if stamp == nil, state == .deleted { return }
        if let stamp, stamp.size > EditorLimits.editableBytes {
            editable = false
            watcher?.stop()
            watcher = nil
            show("The file grew past 2 MB: read-only.")
            return
        }
        let diskText = stamp == nil ? nil : readDiskText()
        switch FileSync.decide(base: base, diskStamp: stamp, diskText: diskText, buffer: text,
                               dirty: isDirty || state == .deleted) {
        case .none:
            break
        case .adoptStamp(let s):
            self.base?.stamp = s
            if state == .dirty { save() }
        case .reload(let t):
            adopt(t, stamp: stamp!)
            show("Reloaded — changed on disk.")
        case .merged(let t):
            replaceText(t)
            self.base = FileSnapshot(stamp: stamp!, text: diskText ?? t)
            state = .dirty
            show("Merged changes from disk.")
            save()
        case .conflict(let d):
            state = .conflict(disk: d)
        case .deleted:
            state = .deleted
        }
    }

    /// The disk text becomes the buffer: clean.
    private func adopt(_ t: String, stamp: FileStamp) {
        replaceText(t)
        base = FileSnapshot(stamp: stamp, text: t)
        state = .clean
    }

    /// Read-only buffers: read the file again (the text is replaced, the scroll kept). Editable ones check the disk.
    package func reloadFromDisk() async {
        guard loaded else { return }
        if editable { checkDisk(); return }
        guard let r = await Self.read(url) else { return }
        if case .binary = r.mode { return }
        if !storage.isEqual(to: Self.normalized(r.text).0) { apply(r, first: false) }
    }

    /// Conflict: the buffer overwrites the disk.
    package func keepMine() {
        guard case .conflict(let d) = state, let base else { return }
        self.base = FileSnapshot(stamp: FileStamp.of(url) ?? base.stamp, text: readDiskText() ?? d)
        state = .dirty
        save()
    }

    /// Conflict: the disk version replaces the buffer.
    package func useDisk() {
        guard case .conflict(let d) = state else { return }
        guard let stamp = FileStamp.of(url) else { state = .deleted; return }
        adopt(readDiskText() ?? d, stamp: stamp)
    }

    /// Deleted: writes the file again.
    package func saveAgain() {
        guard editable, state == .deleted else { return }
        let t = text
        do { try write(t) } catch {
            show("Couldn't save: \(error.localizedDescription)")
            return
        }
        guard let stamp = FileStamp.of(url) else { return }
        base = FileSnapshot(stamp: stamp, text: t)
        state = .clean
        if watches { startWatcher() }
        onSaved?()
    }

    private func startWatcher() {
        watcher?.stop()
        watcher = FileWatcher(url: url) { [weak self] in self?.checkDisk() }
    }

    /// Saves, then stops the watcher and the timers.
    package func close() {
        save()
        autosave?.cancel()
        noteTask?.cancel()
        highlightTask?.cancel()
        watcher?.stop()
        watcher = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func show(_ message: String) {
        note = message
        noteTask?.cancel()
        noteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.note = nil
        }
    }
}
