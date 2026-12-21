import AIStudioLibrary
import Agent
import AppKit
import CodeEditing
import Foundation
import LLMClient
import UniformTypeIdentifiers
import ChatKit

/// The side panel's Files tab: the project's files (what `list_files` sees: git's tracked and untracked files without
/// ignored ones), a previewed file, and links to files in replies.
extension ChatsModel {
    /// Lists the project's files again (a listing in progress runs once more when it ends).
    package func refreshProjectFiles(_ doc: ChatDocument) {
        guard doc.isCoding, let root = doc.projectURL else { return }
        if doc.filesRefreshing {
            doc.filesRefreshAgain = true
            return
        }
        doc.filesRefreshing = true
        Task { @MainActor [weak doc] in
            repeat {
                doc?.filesRefreshAgain = false
                let paths = await ProjectFiles.list(in: root)
                let (tree, index) = await Task.detached {
                    let t = FileTree(paths: paths)
                    return (t, ProjectFileIndex(root: root.standardizedFileURL.path, paths: t.files))
                }.value
                guard let doc else { return }
                if doc.fileTree != tree {
                    doc.fileTree = tree
                    doc.fileIndex = index
                }
                // Tabs restored from the chat whose files are gone are dropped, once (a file deleted while open
                // keeps its tab and shows the "deleted" bar).
                if !doc.restoredTabsChecked, doc.fileTree != nil {
                    doc.restoredTabsChecked = true
                    let before = doc.openFiles.list.tabs
                    doc.openFiles.list.keepOnly(doc.fileTree?.files ?? [])
                    if doc.openFiles.list.tabs != before { persistOpenFiles(doc) }
                }
            } while doc?.filesRefreshAgain == true
            doc?.filesRefreshing = false
        }
    }

    /// After a tool call that may have changed files: list them again (if they were listed) and re-read the preview.
    func projectFilesChanged(_ doc: ChatDocument) {
        doc.filesRevision += 1
        if doc.fileTree != nil { refreshProjectFiles(doc) }
        checkOpenFiles(doc)
    }

    /// Opens the Files tab on a project file (a path relative to the project, or absolute inside it), its folders
    /// open, at a line.
    package func showProjectFile(_ doc: ChatDocument, path: String, line: Int? = nil) {
        guard let rel = relativeProjectPath(doc, path) else { return }
        openFile(doc, rel, lines: line.map { $0...$0 }, pin: false)
        doc.fileFilter = ""
        doc.expandedFolders.formUnion(FileTree.parents(of: rel))
        if doc.sidePanel != .files { showSidePanel(doc, .files) } else if doc.fileTree == nil { refreshProjectFiles(doc) }
    }

    // MARK: open files

    /// The editable buffer for an open file, made and wired on first use (nil for images, PDFs…).
    package func fileBuffer(_ doc: ChatDocument, _ rel: String) -> FileBuffer? {
        guard let root = doc.projectURL else { return nil }
        if doc.openFiles.wire == nil {
            doc.openFiles.wire = { [weak self, weak doc] rel, buffer in
                buffer.onEdited = { [weak doc] in doc?.openFiles.list.pin(rel) }
                buffer.textView.filePath = rel
                buffer.onReply = { [weak self, weak doc, weak buffer] range in
                    if let self, let doc, let buffer { self.quoteFile(doc, rel, buffer, range) }
                }
                buffer.onSaved = { [weak self, weak doc] in
                    if let self, let doc { self.refreshGitSoon(doc) }
                }
            }
        }
        return doc.openFiles.buffer(rel, root: root)
    }

    /// Reply from a file: the selected lines (whole lines; the caret's line when nothing is selected) go in the quote
    /// bar with their path and numbers, and the message field gets the focus. The file is saved first, so the agent
    /// reads what the quote shows.
    func quoteFile(_ doc: ChatDocument, _ rel: String, _ buffer: FileBuffer, _ range: NSRange) {
        buffer.save()
        let lines = TextLines(buffer.text)
        let span = lines.lineSpan(of: range)
        let text = (buffer.text as NSString).substring(with: lines.range(ofLines: span))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        doc.replyTo = ChatQuote(file: rel, startLine: span.lowerBound, endLine: span.upperBound, text: text)
        doc.composerFocusRequest += 1
    }

    /// Shows a file as the active tab (a click replaces the transient tab; `pin` keeps it), at lines. Switching tabs
    /// saves the one left.
    package func openFile(_ doc: ChatDocument, _ rel: String, lines: ClosedRange<Int>? = nil, pin: Bool = false) {
        if let a = doc.openFiles.list.active { doc.openFiles.buffers[a]?.save() }
        let old = doc.openFiles.list.transient
        doc.openFiles.list.open(rel, pin: pin)
        if let old, old != rel, !doc.openFiles.list.tabs.contains(old) { doc.openFiles.remove(old) }
        if let buffer = fileBuffer(doc, rel), let lines { buffer.reveal(lines: lines) }
        persistOpenFiles(doc)
    }

    /// Closes a tab (saving the file).
    package func closeFile(_ doc: ChatDocument, _ rel: String) {
        doc.openFiles.remove(rel)
        doc.openFiles.list.close(rel)
        if doc.openFiles.list.tabs.isEmpty { doc.editorExpanded = false }
        persistOpenFiles(doc)
    }

    /// Writes every open file's unsaved edits (before a message is sent, on closing the chat, on quit).
    package func flushOpenFiles(_ doc: ChatDocument) { doc.openFiles.all.forEach { $0.save() } }

    /// Looks at the disk for every open file (the app became active, the agent ran a tool).
    package func checkOpenFiles(_ doc: ChatDocument) { doc.openFiles.all.forEach { $0.checkDisk() } }

    /// Saves and closes every buffer when the chat is unloaded; the tabs stay.
    package func closeOpenFiles(_ doc: ChatDocument) { doc.openFiles.removeAll() }

    /// Saves the tabs with the chat.
    func persistOpenFiles(_ doc: ChatDocument) {
        let tabs = doc.openFiles.list.tabs
        doc.transcript.openFiles = tabs.isEmpty ? nil : tabs
        doc.transcript.activeFile = doc.openFiles.list.active
        saveChat(doc)
    }

    /// A path as the project's relative path, when it's inside the project.
    package func relativeProjectPath(_ doc: ChatDocument, _ path: String) -> String? {
        guard let root = doc.projectURL?.standardizedFileURL.path else { return nil }
        var p = path
        if p.hasPrefix("file://"), let u = URL(string: p) { p = u.path }
        if p.hasPrefix("/") {
            let std = URL(fileURLWithPath: p).standardizedFileURL.path
            guard std.hasPrefix(root + "/") else { return nil }
            return String(std.dropFirst(root.count + 1))
        }
        if p.hasPrefix("./") { p = String(p.dropFirst(2)) }
        return p.isEmpty ? nil : p
    }

    /// Adds `path` (in backticks) to the message being written.
    package func mentionInDraft(_ doc: ChatDocument, _ path: String) {
        let sep = doc.draft.isEmpty || doc.draft.hasSuffix(" ") || doc.draft.hasSuffix("\n") ? "" : " "
        doc.draft += sep + "`\(path)` "
    }

    /// A link the chat's text was clicked on: a project file (`aistudio-file:`) opens in the Files tab, a media file
    /// in the viewer. Returns false for links the system should open.
    package func openChatLink(_ url: URL, in doc: ChatDocument) -> Bool {
        if url.scheme == ChatLinks.scheme {
            guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let path = c.queryItems?.first(where: { $0.name == "path" })?.value else { return true }
            let line = c.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init)
            if doc.isCoding { showProjectFile(doc, path: path, line: line) }
            return true
        }
        // Web links in a coding chat open in the side panel's Browser tab (⌘-click: the default browser).
        if doc.isCoding, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           !NSEvent.modifierFlags.contains(.command) {
            openWebPage(doc, url)
            return true
        }
        if url.isFileURL {
            if doc.isCoding, relativeProjectPath(doc, url.path) != nil {
                showProjectFile(doc, path: url.path)
            } else {
                chatViewer = ChatViewerItem(urls: [url], index: 0)
            }
            return true
        }
        return false
    }
}
