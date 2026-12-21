import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import CodeEditing
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGSurfaces
import NodesRemote

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// What the side panel's controls do: on the paths the SwiftUI panel's took (`ChatsModel`'s calls).
extension SideMirror {
    /// Runs a "side/…" action; false when it does nothing (a button that isn't there, a file that isn't).
    func invoke(_ name: String) -> Bool {
        guard let chats, name.hasPrefix("side/") else { return false }
        let doc = self.doc
        let a = String(name.dropFirst(5))
        func arg(_ prefix: String) -> String? { a.hasPrefix(prefix) ? String(a.dropFirst(prefix.count)) : nil }
        let root = doc.projectURL
        defer { self.scheduleAll() }
        switch a {
        case "toggle": chats.toggleSidePanel(doc)
        case "files:refresh": chats.refreshProjectFiles(doc)
        case "files:collapse": doc.expandedFolders = []
        case "files:fold:open": return self.fold(open: true)
        case "files:fold:close": return self.fold(open: false)
        case "files:enter":
            guard let cur = self.cursor ?? doc.openFiles.list.active, let row = self.rows.first(where: { $0.path == cur }) else { return false }
            self.click(row)
        case "editor:widen": self.widen()
        case "editor:expand":
            guard doc.openFiles.list.active != nil || doc.editorExpanded else { return false }
            doc.editorExpanded.toggle()
        case "editor:source", "editor:rendered":
            guard let rel = doc.openFiles.list.active else { return false }
            if a == "editor:source" { self.markdownSource.insert(rel) } else { self.markdownSource.remove(rel) }
        case "editor:reply":
            guard let rel = doc.openFiles.list.active, let b = doc.openFiles.buffers[rel] else { return false }
            b.textView.mgReplyWithSelection(nil)
        case "editor:mention":
            guard let rel = doc.openFiles.list.active else { return false }
            chats.mentionInDraft(doc, rel)
        case "editor:openDefault", "editor:reveal", "editor:copyPath":
            guard let rel = doc.openFiles.list.active, let root else { return false }
            let url = root.appendingPathComponent(rel)
            if a == "editor:copyPath" { Self.copy(url.path) } else if a == "editor:reveal" { Self.reveal(url) } else { Self.openDefault(url) }
        case "editor:keepMine", "editor:useDisk", "editor:saveAgain":
            guard let rel = doc.openFiles.list.active, let b = doc.openFiles.buffers[rel] else { return false }
            if a == "editor:keepMine" { b.keepMine() } else if a == "editor:useDisk" { b.useDisk() } else { b.saveAgain() }
        case "changes:refresh": chats.refreshGitSoon(doc)
        case "changes:dismissError": doc.gitError = nil
        case "changes:includeAll": doc.commitExcluded = []
        case "changes:draft":
            guard doc.modelKey != nil, !doc.drafting else { return false }
            Task { await chats.draftCommitMessage(doc) }
        case "changes:commit", "changes:commitPush":
            guard let git = doc.git, !doc.commitDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  git.status.files.contains(where: { !doc.commitExcluded.contains($0.path) }) else { return false }
            if a == "changes:commit" {
                Task { _ = await chats.commit(doc, push: false) }
            } else {
                guard let branch = git.status.branch else { return false }
                GitFacts.confirmPush(chats, branch: branch) { Task { _ = await chats.commit(doc, push: true) } }
            }
        case "pr:open":
            guard doc.git?.pr != nil, !ServerConnection.isAutomatedRun else { return false }
            chats.openPullRequest(doc)
        case "pr:create":
            guard let git = doc.git, !git.onBase, git.aheadOfBase > 0, git.ghReady else { return false }
            chats.openPRSheet(doc)
        case "plans:planMode":
            guard doc.mode != .plan else { return false }
            doc.mode = .plan
            doc.composerFocusRequest += 1
        case "plans:copy":
            guard let plan = self.selectedPlan(chats) else { return false }
            Self.copy(plan.plan)
        case "flow:stop":
            guard let id = doc.flowPanelRunID, let c = chats.flowController(id), c.run.status == .running, !c.readOnly else { return false }
            c.stop()
        case "flow:close":
            guard doc.flowPanelRunID != nil else { return false }
            chats.closeFlowPanel(doc)
        case "web:back", "web:forward", "web:reload", "web:stop", "web:actualSize":
            guard let page = doc.webPage else { return false }
            switch a {
            case "web:back": guard page.canGoBack else { return false }; page.view.goBack()
            case "web:forward": guard page.canGoForward else { return false }; page.view.goForward()
            case "web:reload": guard page.url != nil else { return false }; page.reload()
            case "web:stop": page.view.stopLoading()
            default: page.view.magnification = 1
            }
        case "web:go":
            guard let url = WebAddress.url(from: self.addressDraft) else {
                var web = self.side.web
                web.addressError = true
                put(self.side, \.web, web)
                return false
            }
            chats.openWebPage(doc, url)
        case "web:openDefault":
            guard let u = doc.webPage?.url, !ServerConnection.isAutomatedRun else { return false }
            NSWorkspace.shared.open(u)
        case "web:copyLink":
            guard let u = doc.webPage?.url else { return false }
            Self.copy(u.absoluteString)
        case "web:close": chats.closeWebPage(doc)
        case "terminal:new":
            _ = chats.newTerminal(doc)
            chats.focusTerminal(doc)
        case "terminal:add":
            guard let t = doc.activeTerminal else { return false }
            chats.addTerminalToChat(doc, t)
        case "terminal:clear":
            guard let t = doc.activeTerminal else { return false }
            t.clear()
        case "terminal:restart":
            guard let t = doc.activeTerminal, !t.running else { return false }
            t.start()
            chats.focusTerminal(doc)
        default:
            if let tab = arg("tab:"), let pane = SidePanel(rawValue: tab) {
                chats.toggleSidePanel(doc, pane)
            } else if let path = arg("files:click:") {
                guard let row = self.rows.first(where: { $0.path == path }) else { return false }
                self.click(row)
            } else if let path = arg("files:pin:") {
                chats.openFile(doc, path, pin: true)
                self.cursor = nil
            } else if let d = arg("files:move:"), let delta = Int(d) {
                return self.move(delta)
            } else if let path = arg("files:mention:") {
                chats.mentionInDraft(doc, path)
            } else if let path = arg("files:browser:"), let root {
                chats.openWebPage(doc, root.appendingPathComponent(path))
            } else if let path = arg("files:openDefault:"), let root {
                Self.openDefault(root.appendingPathComponent(path))
            } else if let path = arg("files:reveal:"), let root {
                Self.reveal(root.appendingPathComponent(path))
            } else if let path = arg("files:copyRel:") {
                Self.copy(path)
            } else if let path = arg("files:copyFull:"), let root {
                Self.copy(root.appendingPathComponent(path).path)
            } else if let path = arg("editor:select:") {
                chats.openFile(doc, path)
            } else if let path = arg("editor:close:") {
                guard doc.openFiles.list.tabs.contains(path) else { return false }
                chats.closeFile(doc, path)
            } else if let scope = arg("changes:scope:") {
                doc.changesScope = scope == "base" ? .base : .uncommitted
            } else if let path = arg("changes:include:") {
                if doc.commitExcluded.contains(path) { doc.commitExcluded.remove(path) } else { doc.commitExcluded.insert(path) }
            } else if let path = arg("changes:select:") {
                doc.selectedChange = path
            } else if let path = arg("changes:openDefault:"), let git = doc.git {
                Self.openDefault(git.root.appendingPathComponent(path))
            } else if let path = arg("changes:reveal:"), let git = doc.git {
                Self.reveal(git.root.appendingPathComponent(path))
            } else if let path = arg("changes:copyPath:") {
                Self.copy(path)
            } else if let path = arg("changes:only:"), let git = doc.git {
                doc.commitExcluded = Set(git.status.files.map(\.path)).subtracting([path])
            } else if let path = arg("changes:revert:"), let change = doc.git?.status.files.first(where: { $0.path == path }) {
                let isNew = change.kind == .untracked || change.kind == .added
                chats.host.alerts.alert("Revert \(change.path)?",
                                        message: isNew ? "The new file is moved to the Trash." : "Its uncommitted changes are lost.",
                                        actions: [.destructive("Revert") { Task { _ = await chats.revertFile(doc, change) } }, .cancel()])
            } else if let id = arg("plans:select:") {
                doc.selectedPlan = id
            } else if let id = arg("plans:openDefault:"), let url = chats.planFile(doc, id) {
                chats.savePlanFiles(doc)
                Self.openDefault(url)
            } else if let id = arg("plans:reveal:"), let url = chats.planFile(doc, id) {
                chats.savePlanFiles(doc)
                Self.reveal(url)
            } else if let id = arg("plans:saveAs:"), let plan = chats.plans(doc).first(where: { $0.callID == id }) {
                guard !ServerConnection.isAutomatedRun else { return false }
                chats.savePlanAs(plan)
            } else if let id = arg("plans:mention:"), let url = chats.planFile(doc, id) {
                chats.savePlanFiles(doc)
                chats.mentionInDraft(doc, url.path)
            } else if let id = arg("flow:agent:"), let run = doc.flowPanelRunID, let c = chats.flowController(run) {
                c.expandedAgent = c.expandedAgent == id ? nil : id
            } else if let id = arg("terminal:select:"), let t = doc.terminals.first(where: { $0.id.uuidString == id }) {
                doc.activeTerminalID = t.id
                chats.focusTerminal(doc)
            } else if let id = arg("terminal:close:"), let t = doc.terminals.first(where: { $0.id.uuidString == id }) {
                chats.closeTerminal(doc, t.id)
            } else {
                return false
            }
        }
        return true
    }

    /// A field's text as typed.
    func field(_ name: String, _ text: String) -> Bool {
        let doc = self.doc
        self.reported[name] = text
        switch name {
        case "files.filter":
            if doc.fileFilter != text { doc.fileFilter = text }
        case "files.treeHeight":
            guard let h = Double(text) else { return false }
            AppDefaults.shared.set(max(100, h), forKey: "filesTreeHeight")
            put(self.side, \.treeHeight, Float(max(100, h)))
        case "changes.commit":
            if doc.commitDraft != text { doc.commitDraft = text }
        case "web.address":
            self.addressDraft = text
            var web = self.side.web
            if web.addressError {
                web.addressError = false
                put(self.side, \.web, web)
            }
        case "side.width":
            guard let w = Double(text), let pane = doc.sidePanel else { return false }
            SidePanelWidths.set(pane, w)
            if pane == .files { doc.filesWideRestore = nil }
            self.schedule(.rail)
        default:
            return false
        }
        return true
    }

    // MARK: The tree

    var rows: [FileTree.Row] { self.doc.fileTree?.rows(expanded: self.doc.expandedFolders, filter: self.doc.fileFilter) ?? [] }

    func click(_ row: FileTree.Row) {
        guard let chats else { return }
        if row.isFolder {
            self.cursor = row.path
            self.toggle(row.path)
        } else {
            chats.openFile(self.doc, row.path)
            self.cursor = nil
        }
    }

    private func toggle(_ path: String) {
        if self.doc.expandedFolders.contains(path) { self.doc.expandedFolders.remove(path) } else { self.doc.expandedFolders.insert(path) }
    }

    private func move(_ d: Int) -> Bool {
        guard let chats else { return false }
        let rows = self.rows
        let cur = self.cursor ?? self.doc.openFiles.list.active
        let i = rows.firstIndex { $0.path == cur }.map { $0 + d } ?? (d > 0 ? 0 : rows.count - 1)
        guard rows.indices.contains(i) else { return false }
        let r = rows[i]
        if r.isFolder { self.cursor = r.path } else {
            chats.openFile(self.doc, r.path)
            self.cursor = nil
        }
        return true
    }

    private func fold(open: Bool) -> Bool {
        let rows = self.rows
        guard let cur = self.cursor ?? self.doc.openFiles.list.active, let r = rows.first(where: { $0.path == cur }) else { return false }
        if r.isFolder {
            if open != r.open { self.toggle(r.path) } else if !open, let parent = FileTree.parents(of: r.path).last { self.cursor = parent }
        } else if !open, let parent = FileTree.parents(of: r.path).last {
            self.cursor = parent
        }
        return true
    }

    /// Widens the Files pane to nearly the window (the chat keeps 420 pt), or puts its width back.
    func widen() {
        let doc = self.doc
        if let before = doc.filesWideRestore {
            SidePanelWidths.set(.files, before)
            doc.filesWideRestore = nil
        } else {
            doc.filesWideRestore = SidePanelWidths.width(.files)
            let window = EditorBridge.canvasView?.window?.contentView?.bounds.width ?? NSApp.keyWindow?.contentView?.bounds.width ?? 1400
            SidePanelWidths.set(.files, min(1000, window - 420))
        }
        self.schedule(.rail)
    }

    func selectedPlan(_ chats: ChatsModel) -> ChatPlan? {
        let all = chats.plans(self.doc)
        return all.first { $0.callID == self.doc.selectedPlan } ?? all.last
    }

    // MARK: AppKit

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    static func reveal(_ url: URL) {
        guard !ServerConnection.isAutomatedRun else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func openDefault(_ url: URL) {
        guard !ServerConnection.isAutomatedRun else { return }
        NSWorkspace.shared.open(url)
    }
}
