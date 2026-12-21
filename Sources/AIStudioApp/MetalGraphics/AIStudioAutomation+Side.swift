import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import CodeEditing
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// A coding chat's side panel, its panes and its code editor (docs/Automation.md ▸ Side panel), on the paths their
/// controls take. A chat is named by `id`; without it, the chat in front. The terminal is only read: the agent's own
/// tools run commands.
extension AIStudioAutomation {
    static var sideCommands: [String: AutomationHost.Command] {
        [
            "side.inspect": { a in
                let (m, side) = try sideMirror(a)
                side.scheduleAll()
                return try await sideSettled(m)
            },
            "side.show": { a in
                let (m, _) = try sideMirror(a)
                let chats = m.app!.chatsModel
                let name = a["pane"].string ?? ""
                if name == "none" || name.isEmpty {
                    // View ▸ Hide Side Panel (⌥⌘S) when it shows.
                    if chats.sidePanelShown(m.doc) { chats.toggleSidePanel(m.doc) }
                } else {
                    guard let pane = SidePanel(rawValue: name) else {
                        throw AutomationError("invalid_argument", "side.show's pane is files, changes, plans, web, terminal, flow or none.")
                    }
                    if pane == .flow, m.doc.flowPanelRunID == nil { throw AutomationError("invalid_state", "No flow run is open in this chat.") }
                    if a["toggle"].bool == true {
                        // The View menu's items and the rail's: the pane shown, or the panel hidden when it shows it.
                        if pane == .terminal { chats.toggleTerminal(m.doc) } else { chats.toggleSidePanel(m.doc, pane) }
                    } else if m.doc.sidePanel != pane || !chats.sidePanelShown(m.doc) {
                        try did(m.invoke("side/tab:" + pane.rawValue), "The pane did not show.")
                    }
                }
                return try await sideSettled(m)
            },
            "side.width": { a in
                let (m, side) = try sideMirror(a)
                guard let w = a["width"].number else { throw AutomationError("invalid_argument", "side.width needs width (300 to 1000 points).") }
                guard m.doc.sidePanel != nil else { throw AutomationError("invalid_state", "The side panel is hidden (side.show first).") }
                // The handle's path: the width it was dragged to.
                try did(side.field("side.width", String(Int(w.rounded()))), "The width was not taken.")
                return try await sideSettled(m)
            },
            "files.reveal": { a in
                let (m, side) = try sideMirror(a)
                let doc = m.doc
                if let filter = a["filter"].string { _ = side.field("files.filter", filter) }
                if a["collapse"].bool == true { try did(m.invoke("side/files:collapse"), "Nothing to collapse.") }
                if let path = a["path"].string {
                    let chats = m.app!.chatsModel
                    guard let rel = chats.relativeProjectPath(doc, path) else { throw AutomationError("invalid_argument", "\(path) is not in the project.") }
                    if doc.sidePanel != .files || !chats.sidePanelShown(doc) { chats.showSidePanel(doc, .files) }
                    if doc.fileTree == nil { try await waitFor(10) { doc.fileTree != nil } }
                    guard let tree = doc.fileTree, tree.files.contains(rel) || tree.rows(expanded: Set(FileTree.parents(of: rel) + [rel]), filter: "").contains(where: { $0.path == rel }) else {
                        throw AutomationError("not_found", "No file or folder \(rel) in the project (git-ignored ones are left out).")
                    }
                    doc.expandedFolders.formUnion(FileTree.parents(of: rel))
                    side.cursor = rel
                    side.scheduleAll()
                }
                return try await sideSettled(m)
            },
            "files.open": { a in
                let (m, side) = try sideMirror(a)
                let doc = m.doc
                let chats = m.app!.chatsModel
                guard let path = a["path"].string, let rel = chats.relativeProjectPath(doc, path) else {
                    throw AutomationError("invalid_argument", "files.open needs path, a file in the project.")
                }
                let line = a["line"].number.map { Int($0) }
                if doc.fileTree == nil { chats.refreshProjectFiles(doc); try await waitFor(10) { doc.fileTree != nil } }
                guard doc.fileTree?.files.contains(rel) == true else { throw AutomationError("not_found", "No file \(rel) in the project.") }
                if a["pin"].bool == true {
                    // A double click in the tree: the tab is kept.
                    try did(m.invoke("side/files:pin:" + rel), "The file did not open.")
                    if let line { chats.fileBuffer(doc, rel)?.reveal(lines: line...line) }
                    doc.expandedFolders.formUnion(FileTree.parents(of: rel))
                } else {
                    // A link to the file in a reply: the Files pane on it, at its line.
                    chats.showProjectFile(doc, path: rel, line: line)
                }
                side.scheduleAll()
                return try await sideSettled(m)
            },
            "files.preview": { a in
                let (m, side) = try sideMirror(a)
                if let mode = a["markdown"].string {
                    guard ["rendered", "source"].contains(mode) else { throw AutomationError("invalid_argument", "files.preview's markdown is rendered or source.") }
                    guard m.doc.openFiles.list.active.map({ PreviewKind.of(URL(fileURLWithPath: $0)) == .markdown }) == true else {
                        throw AutomationError("invalid_state", "The file shown is not Markdown.")
                    }
                    try did(m.invoke(mode == "source" ? "side/editor:source" : "side/editor:rendered"), "No file is open.")
                }
                if let expanded = a["expanded"].bool, expanded != m.doc.editorExpanded {
                    try did(m.invoke("side/editor:expand"), "No file is open.")
                }
                if let close = a["close"].string {
                    try did(m.invoke("side/editor:close:" + close), "No tab \(close).")
                }
                side.scheduleAll()
                await AutomationHost.settle()
                try await Task.sleep(for: .milliseconds(80))
                return try editorInspect(m)
            },
            "changes.inspect": { a in
                let (m, side) = try sideMirror(a)
                side.scheduleAll()
                await AutomationHost.settle()
                try await Task.sleep(for: .milliseconds(60))
                return try changesInspect(m)
            },
            "changes.diff": { a in
                let (m, side) = try sideMirror(a)
                let doc = m.doc
                let chats = m.app!.chatsModel
                if doc.sidePanel != .changes || !chats.sidePanelShown(doc) { chats.showSidePanel(doc, .changes) }
                if doc.git == nil { await chats.refreshGit(doc) }
                guard let git = doc.git else { throw AutomationError("invalid_state", "The project is not a git repository.") }
                if let scope = a["scope"].string {
                    guard ["uncommitted", "base"].contains(scope) else { throw AutomationError("invalid_argument", "changes.diff's scope is uncommitted or base.") }
                    try did(m.invoke("side/changes:scope:" + scope), "The scope did not change.")
                }
                if let path = a["path"].string {
                    let files = doc.changesScope == .base ? git.baseChanges : git.status.files
                    guard files.contains(where: { $0.path == path }) else { throw AutomationError("not_found", "\(path) has no changes here (changes.inspect lists them).") }
                    // A click on its row.
                    try did(m.invoke("side/changes:select:" + path), "The change was not selected.")
                }
                side.scheduleAll()
                await AutomationHost.settle()
                let want = a["path"].string
                try await waitFor(10) { side.side.diff.state != "loading" && (want == nil || side.side.diff.path == want) }
                return try changesInspect(m)
            },
            "plans.inspect": { a in
                let (m, side) = try sideMirror(a)
                if let id = a["select"].string {
                    guard m.app!.chatsModel.plans(m.doc).contains(where: { $0.callID == id }) else { throw AutomationError("not_found", "No plan \(id).") }
                    try did(m.invoke("side/plans:select:" + id), "The plan was not selected.")
                }
                side.scheduleAll()
                await AutomationHost.settle()
                try await Task.sleep(for: .milliseconds(60))
                let p = side.side.plans
                return [
                    "count": .number(Double(p.count)),
                    "selected": .string(p.callID), "status": .string(p.statusLine), "waiting": .bool(p.waiting),
                    "markdown": .string(String(p.markdown.prefix(2000))),
                    "plans": .array(side.side.planRows.map { ["id": .string($0.callID), "title": .string($0.title), "line": .string($0.line)] }),
                ]
            },
            "web.open": { a in
                let (m, side) = try sideMirror(a)
                guard let address = a["url"].string else { throw AutomationError("invalid_argument", "web.open needs url (an address, a file URL, or about:blank).") }
                if m.doc.sidePanel != .web || !(m.app!.chatsModel.sidePanelShown(m.doc)) { try did(m.invoke("side/tab:web"), "The Browser tab did not show.") }
                // What typing the address and Return do.
                _ = side.field("web.address", address)
                try did(m.invoke("side/web:go"), "“\(address)” is not a web address.")
                if a["wait"].bool != false { try? await waitFor(15) { m.doc.webPage?.loading == false } }
                return try await webSettled(m)
            },
            "web.back": { a in
                let (m, _) = try sideMirror(a)
                try did(m.invoke("side/web:back"), "There is no page to go back to.")
                try? await waitFor(10) { m.doc.webPage?.loading == false }
                return try await webSettled(m)
            },
            "web.forward": { a in
                let (m, _) = try sideMirror(a)
                try did(m.invoke("side/web:forward"), "There is no page to go forward to.")
                try? await waitFor(10) { m.doc.webPage?.loading == false }
                return try await webSettled(m)
            },
            "web.reload": { a in
                let (m, _) = try sideMirror(a)
                try did(m.invoke("side/web:reload"), "No page is open.")
                try? await waitFor(10) { m.doc.webPage?.loading == false }
                return try await webSettled(m)
            },
            "terminal.inspect": { a in
                let (m, side) = try sideMirror(a)
                side.scheduleAll()
                await AutomationHost.settle()
                let lines = Int(a["lines"].number ?? 20)
                let active = m.doc.activeTerminal
                return [
                    "shown": .bool(side.side.pane == "terminal"),
                    "terminals": .array(m.doc.terminals.enumerated().map { i, t in
                        ["index": .number(Double(i + 1)), "id": .string(t.id.uuidString), "title": .string(t.title),
                         "running": .bool(t.running), "exitCode": t.exitCode.map { .number(Double($0)) } ?? .null,
                         "active": .bool(t === active)]
                    }),
                    "text": .string(active?.text(lastLines: max(1, min(lines, 500))) ?? ""),
                    "exited": .string(side.side.terminal.exited),
                ]
            },
            "code.open": { a in
                let (m, side) = try sideMirror(a)
                let doc = m.doc
                let chats = m.app!.chatsModel
                guard let path = a["path"].string, let rel = chats.relativeProjectPath(doc, path) else {
                    throw AutomationError("invalid_argument", "code.open needs path, a text file in the project.")
                }
                if doc.fileTree == nil { chats.refreshProjectFiles(doc); try await waitFor(10) { doc.fileTree != nil } }
                guard doc.fileTree?.files.contains(rel) == true else { throw AutomationError("not_found", "No file \(rel) in the project.") }
                let line = a["line"].number.map { Int($0) }
                chats.showProjectFile(doc, path: rel, line: line)
                if a["pin"].bool != false { chats.openFile(doc, rel, pin: true) }
                guard let buffer = chats.fileBuffer(doc, rel) else { throw AutomationError("invalid_argument", "\(rel) is not a text file (files.open shows it).") }
                await buffer.load()
                if let line { buffer.reveal(lines: line...line) }
                side.scheduleAll()
                await AutomationHost.settle()
                try await Task.sleep(for: .milliseconds(80))
                // The window makes the editor and selects the line on its own thread: wait until its document shows
                // the line selected (the reveal clamps a line past the end to the last), not a fixed time.
                if let line { await waitForReveal(buffer, line: line) }
                return try await codeInspect(m)
            },
            "code.inspect": { a in
                let (m, side) = try sideMirror(a)
                side.scheduleAll()
                await AutomationHost.settle()
                return try await codeInspect(m, full: a["text"].bool == true)
            },
            "code.edit": { a in
                let (m, side) = try sideMirror(a)
                let buffer = try activeBuffer(m)
                guard buffer.editable else { throw AutomationError("invalid_state", "The file is read-only.") }
                let ns = buffer.text as NSString
                let lines = TextLines(buffer.text)
                let range: NSRange
                let text: String
                if let whole = a["text"].string {
                    range = NSRange(location: 0, length: ns.length)
                    text = whole
                } else if let find = a["find"].string, let replace = a["replace"].string {
                    let r = ns.range(of: find)
                    guard r.location != NSNotFound else { throw AutomationError("not_found", "“\(find)” is not in the file.") }
                    range = r
                    text = replace
                } else if let insert = a["insert"].string {
                    if let line = a["line"].number.map({ Int($0) }) {
                        guard line >= 1, line <= lines.count + 1 else { throw AutomationError("invalid_argument", "line is 1 to \(lines.count + 1).") }
                        // line and column count from 1, as an editor shows them.
                        range = NSRange(location: line > lines.count ? ns.length : lines.offset(line: line, column: max(0, Int(a["column"].number ?? 1) - 1)), length: 0)
                    } else {
                        range = buffer.selection
                    }
                    text = insert
                } else {
                    throw AutomationError("invalid_argument", "code.edit needs text (all of it), find and replace, or insert (at line and column, else the selection).")
                }
                // As typing does: one undo step, the tab kept, saved a second later.
                try did(buffer.edit(replacing: range, with: text), "The edit was not taken.")
                side.scheduleAll()
                await AutomationHost.settle()
                return try await codeInspect(m)
            },
            "code.save": { a in
                let (m, side) = try sideMirror(a)
                let buffer = try activeBuffer(m)
                guard buffer.editable else { throw AutomationError("invalid_state", "The file is read-only.") }
                buffer.save()
                side.scheduleAll()
                await AutomationHost.settle()
                return try await codeInspect(m)
            },
            "code.reply": { _ in
                let model = try ready()
                // Edit ▸ Reply with Selection (⌘L), the file header's Reply: on the chat in front, as the menu acts.
                guard let doc = model.activeChat, doc.isCoding else {
                    throw AutomationError("invalid_state", "No coding chat is in front (chat.open one).")
                }
                let m = try chatMirror(["id": .string(doc.id.uuidString)])
                try did(model.selectedCodeLines() != nil,
                        "No lines are selected in the code editor (code.open with a line selects it; the Files pane shows the editor).")
                let before = doc.composerFocusRequest
                try did(model.replyWithSelection() && doc.composerFocusRequest != before, "The selected lines are blank: nothing to quote.")
                m.scheduleMirror()
                try? await waitFor(2) { m.chat.model.composer.quoteText == doc.replyTo?.text }
                await AutomationHost.settle()
                var r = try chatInspect(m)
                if case .object(var o) = r, let q = doc.replyTo {
                    o["replyTo"] = ["path": .string(q.path ?? ""), "startLine": .number(Double(q.startLine ?? 0)),
                                    "endLine": .number(Double(q.endLine ?? 0)), "text": .string(q.text)]
                    r = .object(o)
                }
                return r
            },
        ]
    }

    /// The coding chat named by `id` (else the one in front) and its side panel's mirror.
    static func sideMirror(_ a: AutomationValue) throws -> (ChatMirror, SideMirror) {
        let m = try chatMirror(a)
        guard m.doc.isCoding else { throw AutomationError("invalid_argument", "The side panel is a coding chat's (chat.new with kind coding).") }
        guard let side = m.side else { throw AutomationError("not_found", "The chat is not in the Centre: chat.open it.") }
        return (m, side)
    }

    private static func activeBuffer(_ m: ChatMirror) throws -> FileBuffer {
        guard let rel = m.doc.openFiles.list.active else { throw AutomationError("invalid_state", "No file is open (code.open first).") }
        guard let buffer = m.app?.chatsModel.fileBuffer(m.doc, rel) else { throw AutomationError("invalid_state", "\(rel) is not a text file.") }
        guard buffer.loaded else { throw AutomationError("not_ready", "The file is still loading.") }
        return buffer
    }

    private static func waitFor(_ seconds: Double, _ done: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { throw AutomationError("timeout", "It did not happen in \(Int(seconds)) s.") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Until the window's document of `buffer` has `line` (from 1) selected, or 3 s: the editor is made and the reveal
    /// applied on the window's thread, later than main asks for it on a busy machine.
    private static func waitForReveal(_ buffer: FileBuffer, line: Int) async {
        let lines = TextLines(buffer.text)
        let want = min(max(line, 1), max(lines.count, 1))
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            if let info = await SideCodeBridge.existing(buffer)?.read() {
                let sel = NSRange(location: info.selection.lowerBound, length: info.selection.count)
                if lines.lineSpan(of: sel).lowerBound == want { return }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private static func sideSettled(_ m: ChatMirror) async throws -> AutomationValue {
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(80))
        return try sideInspect(m)
    }

    private static func webSettled(_ m: ChatMirror) async throws -> AutomationValue {
        m.side?.scheduleAll()
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(60))
        let page = m.doc.webPage
        let w = m.chat.side.web
        return [
            "url": .string(page?.url?.absoluteString ?? ""), "title": .string(page?.title ?? ""),
            "loading": .bool(w.loading), "canBack": .bool(w.canBack), "canForward": .bool(w.canForward),
            "pageError": .string(w.error), "address": .string(m.chat.side.address.text), "addressError": .bool(w.addressError),
        ]
    }

    static func sideInspect(_ m: ChatMirror) throws -> AutomationValue {
        let s = m.chat.side
        var pane: [String: AutomationValue] = [:]
        switch s.pane {
        case "files":
            pane = [
                "rows": .array(s.fileRows.prefix(400).map { r in
                    var o: [String: AutomationValue] = ["path": .string(r.path), "folder": .bool(r.folder)]
                    if r.folder { o["open"] = .bool(r.open) }
                    if r.selected { o["selected"] = .bool(true) }
                    if !r.mark.isEmpty { o["mark"] = .string(r.mark) }
                    return .object(o)
                }),
                "filter": .string(s.filter.text), "refreshing": .bool(s.files.refreshing), "empty": .string(s.files.empty),
                "editing": .bool(s.files.editing),
            ]
        case "changes": pane = ["changes": try changesInspect(m)]
        case "plans": pane = ["plans": .number(Double(s.plans.count)), "selected": .string(s.plans.callID)]
        case "web": pane = ["url": .string(m.doc.webPage?.url?.absoluteString ?? ""), "pageError": .string(s.web.error), "loading": .bool(s.web.loading)]
        case "terminal": pane = ["terminals": .number(Double(s.terminal.tabs.count)), "exited": .string(s.terminal.exited)]
        case "flow": pane = ["run": .string(s.flow.name), "status": .string(s.flow.status), "agents": .number(Double(s.flow.groups.reduce(0) { $0 + $1.agents.count }))]
        default: break
        }
        return [
            "id": .string(m.chat.id),
            "pane": .string(s.pane), "shown": .bool(!s.pane.isEmpty && m.chat.model.sideShown),
            "width": .number(Double(s.width)),
            "rail": .array(s.rail.map { r in
                ["pane": .string(r.id), "label": .string(r.label), "selected": .bool(r.selected), "badge": .string(r.badge)]
            }),
            "detail": .object(pane),
            "editor": try editorInspect(m),
        ]
    }

    static func editorInspect(_ m: ChatMirror) throws -> AutomationValue {
        let e = m.chat.side.editor
        let p = e.preview
        return [
            "expanded": .bool(m.doc.editorExpanded),
            "tabs": .array(e.tabs.map { t in
                ["path": .string(t.path), "title": .string(t.title), "active": .bool(t.active), "transient": .bool(t.transient),
                 "dirty": .bool(t.dirty), "deleted": .bool(t.deleted)]
            }),
            "preview": [
                "kind": .string(p.kind), "path": .string(p.path), "source": .bool(p.source), "loading": .bool(p.loading),
                "error": .string(p.error), "bar": .string(p.bar?.message ?? ""), "markdown": .string(String(p.markdown.prefix(400))),
            ],
            "widened": .bool(e.widened),
        ]
    }

    static func changesInspect(_ m: ChatMirror) throws -> AutomationValue {
        let s = m.chat.side
        let c = s.changes
        return [
            "repo": .bool(c.repo), "scope": .string(c.scope), "scopes": .array(c.scopes.map { .string($0.title) }),
            "gitError": .string(c.error), "empty": .string(c.empty),
            "rows": .array(s.changeRows.map { r in
                var o: [String: AutomationValue] = ["path": .string(r.path), "letter": .string(r.letter), "selected": .bool(r.selected)]
                if let inc = r.included { o["included"] = .bool(inc) }
                if !r.added.isEmpty { o["added"] = .string(r.added) }
                if !r.removed.isEmpty { o["removed"] = .string(r.removed) }
                return .object(o)
            }),
            "diff": ["path": .string(s.diff.path), "state": .string(s.diff.state), "lines": .number(Double(s.diff.lines.count)),
                     "more": .number(Double(s.diff.more)),
                     "text": .string(s.diff.lines.prefix(40).map { l in
                         (l.kind == .added ? "+" : l.kind == .removed ? "-" : l.kind == .hunk ? "" : " ") + l.text
                     }.joined(separator: "\n"))],
            "commit": ["shown": .bool(c.commitShown), "title": .string(c.commitTitle), "enabled": .bool(c.commitEnabled),
                       "message": .string(s.commit.text), "coAuthor": .string(c.coAuthor)],
            "footer": .string(c.footer), "pr": c.footer == "pr" ? ["number": .number(Double(c.pr.number)), "state": .string(c.pr.state)] : .null,
        ]
    }

    static func codeInspect(_ m: ChatMirror, full: Bool = false) async throws -> AutomationValue {
        guard let rel = m.doc.openFiles.list.active else { return ["open": .bool(false), "tabs": .array(m.doc.openFiles.list.tabs.map { .string($0) })] }
        guard let buffer = m.doc.openFiles.buffers[rel] else {
            return ["open": .bool(true), "path": .string(rel), "text": .bool(false)]
        }
        let state: String = switch buffer.state {
        case .clean: "clean"
        case .dirty: "dirty"
        case .conflict: "conflict"
        case .deleted: "deleted"
        }
        let mode: String = switch buffer.mode {
        case .editable: "editable"
        case .plainEditable: "plainEditable"
        case .readOnly: "readOnly"
        case .partial: "partial"
        case .binary: "binary"
        }
        // The window's document, read on its thread: what the editor shows, and whether it is the buffer's text.
        let info = await SideCodeBridge.existing(buffer)?.read(text: true)
        let text = buffer.text
        let sel = info.map { NSRange(location: $0.selection.lowerBound, length: $0.selection.count) } ?? buffer.selection
        let span = buffer.loaded && !text.isEmpty ? TextLines(text).lineSpan(of: sel) : 1...1
        var document: AutomationValue = ["shown": .bool(false)]
        if let info {
            document = [
                "shown": .bool(true), "length": .number(Double(info.length)), "lines": .number(Double(info.lines)),
                "revision": .number(Double(info.revision)), "pending": .number(Double(info.pending)),
                "inSync": .bool(info.pending == 0 && info.revision == buffer.revision && info.text == text),
                "styledLines": .number(Double(info.styledLines)), "folds": .number(Double(info.folds)),
                "canUndo": .bool(info.canUndo),
            ]
        }
        return [
            "open": .bool(true), "path": .string(rel), "loaded": .bool(buffer.loaded), "editable": .bool(buffer.editable),
            "state": .string(state), "mode": .string(mode), "dirty": .bool(buffer.isDirty),
            "language": .string(buffer.languageName ?? ""), "note": .string(buffer.note ?? ""),
            "transient": .bool(m.doc.openFiles.list.isTransient(rel)),
            "selection": ["location": .number(Double(sel.location)), "length": .number(Double(sel.length)),
                          "firstLine": .number(Double(span.lowerBound)), "lastLine": .number(Double(span.upperBound))],
            "length": .number(Double((text as NSString).length)),
            "lines": .number(Double(TextLines(text).count)),
            "text": .string(full ? text : String(text.prefix(2000))),
            "canUndo": .bool(info?.canUndo ?? buffer.canUndo),
            "revision": .number(Double(buffer.revision)),
            "document": document,
        ]
    }
}
