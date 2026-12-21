import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import MGSurfaces
import XCTest

/// A coding chat's side panel and the chat's sheets, headless, from fixture data: the rail, each pane, the editor
/// area, and what their controls ask the app (phase 5.5). The goldens replace the snapshot tool's side-panel shots.
@MainActor
final class CodingSidePanelTests: XCTestCase {
    private static let id = "7A2C1D4E-2B0A-4C1E-9E61-1D9A0A9C0202"

    private func rail(_ pane: String) -> [SideRailItem] {
        [("files", "Files", "folder", ""), ("changes", "Changes", "plusminus", "3"), ("plans", "Plans", "list.bullet.clipboard", "1"),
         ("web", "Browser", "globe", ""), ("terminal", "Terminal", "terminal", "")].map { id, title, symbol, badge in
            var r = SideRailItem()
            r.id = id
            r.title = title
            r.symbol = symbol
            r.badge = badge
            r.selected = id == pane
            r.label = badge.isEmpty ? title : "\(title), \(badge)"
            r.help = title
            return r
        }
    }

    private func chat(_ store: ChatSurfaceStore, pane: String) -> ChatSurfaceChat {
        let chat = store.chat(Self.id)
        let s = chat.side
        s.pane = pane
        s.width = 380
        s.rail = self.rail(pane)
        // Files
        var files = SideFilesData()
        files.editing = true
        s.files = files
        s.fileRows = [("Sources", 0, true, true, ""), ("Sources/App", 1, true, true, "•"), ("Sources/App/main.swift", 2, false, false, "M"),
                      ("README.md", 0, false, false, ""), ("Package.swift", 0, false, false, "A")].map { path, depth, folder, open, mark in
            var r = SideFileRow()
            r.path = path
            r.name = (path as NSString).lastPathComponent
            r.depth = depth
            r.folder = folder
            r.open = open
            r.mark = mark
            r.markTone = mark == "A" ? "success" : "warning"
            r.selected = path == "README.md"
            r.menu = [.item("Copy Relative Path", "side/files:copyRel:" + path)]
            return r
        }
        var editor = SideEditorData()
        var t1 = SideFileTab()
        t1.path = "README.md"
        t1.title = "README.md"
        t1.active = true
        var t2 = SideFileTab()
        t2.path = "Sources/App/main.swift"
        t2.title = "main.swift"
        t2.transient = true
        t2.dirty = true
        editor.tabs = [t1, t2]
        var p = SidePreviewData()
        p.kind = "markdown"
        p.path = "README.md"
        p.file = "/tmp/README.md"
        p.title = "README.md"
        p.mention = true
        p.markdown = "# Smoke\n\nA **project** with a list:\n\n- one\n- two\n"
        editor.preview = p
        s.editor = editor
        // Changes
        var c = SideChangesData()
        c.repo = true
        c.scopes = [SideOption("uncommitted", "Uncommitted (2)"), SideOption("base", "vs main (3)")]
        c.commitShown = true
        c.commitTitle = "Commit 1 of 2"
        c.commitEnabled = true
        c.draftEnabled = true
        c.draftHelp = "Write the message with Qwen"
        c.coAuthor = "Co-Authored-By: Qwen <noreply@example.com>"
        c.footer = "create"
        s.changes = c
        s.changeRows = [("Sources/App/main.swift", "M", "warning", "+3", "−1", true, true), ("Notes.md", "U", "success", "+12", "", false, false)]
            .map { path, letter, tone, added, removed, selected, included in
                var r = SideChangeRow()
                r.path = path
                r.name = (path as NSString).lastPathComponent
                r.folder = (path as NSString).deletingLastPathComponent
                r.letter = letter
                r.tone = tone
                r.added = added
                r.removed = removed
                r.selected = selected
                r.included = included
                return r
            }
        var d = SideDiffData()
        d.path = "Sources/App/main.swift"
        d.state = "lines"
        d.lines = [DiffLine(kind: .hunk, text: "@@ -1,3 +1,5 @@"), DiffLine(kind: .context, text: "let line1 = 1", oldLine: 1, newLine: 1),
                   DiffLine(kind: .removed, text: "let line2 = 2", oldLine: 2), DiffLine(kind: .added, text: "let line2 = 20", newLine: 2),
                   DiffLine(kind: .added, text: "let total = line2 * 2", newLine: 3)]
        s.diff = d
        s.commit = SideText("Fix the totals", revision: 1)
        // Plans
        var plan = SidePlanRow()
        plan.callID = "p1"
        plan.title = "Add a greeting"
        plan.line = "Dec 21, 2026 at 09:00 · Waiting for approval"
        plan.status = "waiting"
        plan.selected = true
        s.planRows = [plan]
        var pd = SidePlansData()
        pd.count = 1
        pd.callID = "p1"
        pd.status = "waiting"
        pd.statusLine = "Waiting for approval"
        pd.markdown = "# Add a greeting\n\n1. Edit `Sources/App/main.swift`\n2. Test it"
        pd.waiting = true
        s.plans = pd
        // The flow run
        var f = SideFlowData()
        f.name = "review"
        f.status = "running"
        f.statusTitle = "Running"
        f.statusTone = "accent"
        f.clock = "1m 05s"
        f.canStop = true
        var a = SideFlowAgent()
        a.id = "a1"
        a.label = "Read the sources"
        a.status = "done"
        a.duration = "42s"
        a.tokens = "12.3k"
        a.last = "Read Sources/App/main.swift"
        var b = SideFlowAgent()
        b.id = "a2"
        b.label = "Fix the bug"
        b.status = "running"
        b.edit = true
        b.duration = "23s"
        b.open = true
        b.steps = ["Edit Sources/App/main.swift", "Run swift test"]
        var g = SideFlowGroup()
        g.title = "Explore"
        g.agents = [a, b]
        f.groups = [g]
        f.logs = ["[review] 2 agents"]
        s.flow = f
        return chat
    }

    private func column(_ store: ChatSurfaceStore, _ pane: String, size: float2 = float2(440, 720)) -> (UIHarness, ChatSurfaceChat) {
        let chat = self.chat(store, pane: pane)
        let h = UIHarness(size: size) { CodingSideColumn(chat: chat, store: store) }
        h.settle()
        return (h, chat)
    }

    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

    private func button(_ h: UIHarness, label: String) -> Button? {
        h.all(Button.self).first { $0.mounted && $0.accessibilityLabel == label }
    }

    private func button(_ h: UIHarness, title: String) -> Button? {
        (h.all(Text.self) + h.overlayAll(Text.self)).first { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
    }

    private func asked(_ store: ChatSurfaceStore, _ count: Int) -> (XCTestExpectation, () -> [ChatAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [ChatAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    // MARK: The rail

    func testTheRailSwitchesPanesAndHidesThePanel() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "files")
        XCTAssertNotNil(store.anchorFrame("side-panel", in: [Self.id]))
        XCTAssertNotNil(store.anchorFrame("side-tab:changes", in: [Self.id]))
        XCTAssertTrue(self.texts(h).contains("3"), "the Changes item counts the changes")
        let (done, actions) = self.asked(store, 2)
        self.button(h, label: "Changes, 3")?.action?()
        self.button(h, label: "Hide the Side Panel")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "side/tab:changes"), .invoke(Self.id, "side/toggle")])
        chat.side.pane = ""
        h.settle()
        XCTAssertNil(store.anchorFrame("side-panel", in: [Self.id]), "hidden, the panel goes")
        XCTAssertNotNil(store.anchorFrame("side-rail", in: [Self.id]), "and the rail stays")
    }

    func testAPaneIsMadeOnceAndKept() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "files")
        let pane = h.all(SideFilesPane.self).first { $0.mounted }
        XCTAssertNotNil(pane)
        chat.side.pane = "plans"
        h.settle()
        XCTAssertNotNil(h.all(SidePlansPane.self).first { $0.mounted })
        chat.side.pane = "files"
        h.settle()
        XCTAssertTrue(h.all(SideFilesPane.self).first { $0.mounted } === pane, "switching back builds nothing")
    }

    // MARK: Files and the editor

    func testTheTreeTheFilterAndTheTabs() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "files")
        let shown = self.texts(h)
        for text in ["Files", "Sources", "App", "main.swift", "README.md", "M", "A", "Smoke"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertNotNil(store.anchorFrame("file-row:Sources/App/main.swift", in: [Self.id]))
        XCTAssertNotNil(store.anchorFrame("file-tab:README.md", in: [Self.id]))
        XCTAssertNotNil(store.anchorFrame("files-expand", in: [Self.id]))
        XCTAssertTrue(h.all(MarkdownText.self).contains { $0.mounted && $0.markdown.hasPrefix("# Smoke") }, "the Markdown file is rendered")
        let (done, actions) = self.asked(store, 3)
        let filter = h.all(TextField.self).first { $0.mounted && $0.prompt == "Filter files" }
        filter?.onTextChange?("main")
        self.button(h, label: "Expand")?.action?()
        self.button(h, label: "Collapse All Folders")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.field(Self.id, "files.filter", "main"), .invoke(Self.id, "side/editor:expand"),
                                   .invoke(Self.id, "side/files:collapse")])
        // Main clears the filter (a link to a file): the field takes it.
        filter?.setText("main", h.context)
        chat.side.filter = SideText("", revision: 2)
        h.settle()
        XCTAssertEqual(filter?.text, "")
    }

    func testTheEditorsBarAndItsButtons() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "files")
        var e = chat.side.editor
        e.preview.kind = "text"
        e.preview.title = "main.swift"
        e.preview.loading = true
        var bar = SideEditorBar()
        bar.message = "This file changed on disk and your edits overlap."
        bar.buttons = [ChatButtonSpec("Keep Mine", action: "side/editor:keepMine"), ChatButtonSpec("Use Disk Version", action: "side/editor:useDisk")]
        bar.anchor = "editor-conflict"
        e.preview.bar = bar
        e.preview.canReply = true
        chat.side.editor = e
        h.settle()
        XCTAssertTrue(self.texts(h).contains("This file changed on disk and your edits overlap."))
        XCTAssertNotNil(store.anchorFrame("editor-conflict", in: [Self.id]))
        XCTAssertNotNil(store.anchorFrame("editor-reply", in: [Self.id]))
        let (done, actions) = self.asked(store, 2)
        self.button(h, title: "Use Disk Version")?.action?()
        self.button(h, title: "Reply")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "side/editor:useDisk"), .invoke(Self.id, "side/editor:reply")])
    }

    // MARK: Changes

    func testChangesRowsDiffAndCommit() {
        let store = ChatSurfaceStore()
        let (h, _) = self.column(store, "changes")
        let shown = self.texts(h)
        for text in ["main.swift", "Notes.md", "+3", "−1", "Commit 1 of 2", "Draft", "Create Pull Request…"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(DiffView.self).filter(\.mounted).count, 1, "the selected change's diff")
        XCTAssertTrue(h.all(TextEditor.self).contains { $0.mounted && $0.label == "Commit message" && $0.document.string == "Fix the totals" })
        let (done, actions) = self.asked(store, 4)
        self.button(h, label: "Include Notes.md in the commit")?.action?()
        self.button(h, title: "Commit 1 of 2")?.action?()
        self.button(h, title: "Draft")?.action?()
        self.button(h, title: "Create Pull Request…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "side/changes:include:Notes.md"), .invoke(Self.id, "side/changes:commit"),
                                   .invoke(Self.id, "side/changes:draft"), .invoke(Self.id, "side/pr:create")])
    }

    // MARK: Plans and the flow run

    func testAPlanWaitingForAnAnswer() {
        let store = ChatSurfaceStore()
        let (h, _) = self.column(store, "plans")
        XCTAssertTrue(self.texts(h).contains("Add a greeting"))
        XCTAssertTrue(h.all(MarkdownText.self).contains { $0.mounted && $0.markdown.hasPrefix("# Add a greeting") })
        let (done, actions) = self.asked(store, 2)
        self.button(h, title: "Approve")?.action?()
        self.button(h, title: "Keep Planning")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "plan:acceptEdits"), .keepPlanning(Self.id, "")])
    }

    func testTheFlowRunsAgents() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "flow")
        let shown = self.texts(h)
        for text in ["review", "Running", "1m 05s", "Explore", "Read the sources", "Fix the bug", "edit", "Run swift test"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertNotNil(store.anchorFrame("flow-close", in: [Self.id]))
        // The clock moves on: only the header is made again.
        let agent = h.all(Text.self).first { $0.mounted && $0.text == "Read the sources" }
        chat.side.flow.clock = "1m 06s"
        h.settle()
        XCTAssertTrue(self.texts(h).contains("1m 06s"))
        XCTAssertTrue(h.all(Text.self).contains { $0 === agent && $0.mounted }, "the agents are kept")
        let (done, actions) = self.asked(store, 2)
        self.button(h, label: "Fix the bug")?.action?()
        self.button(h, label: "Close Run")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "side/flow:agent:a2"), .invoke(Self.id, "side/flow:close")])
    }

    // MARK: The browser and the terminal

    func testTheBrowserAndTheTerminalWithoutPages() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.column(store, "web")
        XCTAssertTrue(self.texts(h).contains("Open a web page"))
        XCTAssertNotNil(store.anchorFrame("web-address", in: [Self.id]))
        let (done, actions) = self.asked(store, 2)
        let field = h.all(TextField.self).first { $0.mounted && $0.prompt == "Enter a web address" }
        field?.onTextChange?("localhost:3000")
        chat.side.pane = "terminal"
        h.settle()
        XCTAssertTrue(self.texts(h).contains("No terminal"))
        self.button(h, title: "New Terminal")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.field(Self.id, "web.address", "localhost:3000"), .invoke(Self.id, "side/terminal:new")])
    }

    // MARK: The chat's sheets

    private func sheets() -> ChatSheetsModel {
        let s = ChatSheetsModel()
        s.chat = Self.id
        s.prTitle = SideText("Add a greeting", revision: 1)
        s.prBody = SideText("## What\n\nA greeting in main.swift.", revision: 1)
        s.prBase = SideText("main", revision: 1)
        s.prCanCreate = true
        s.memoryScope = "This project."
        s.memoryEntries = [ChatMemoryEntry(name: "build", type: "project", description: "How the app builds"),
                           ChatMemoryEntry(name: "style", type: "feedback", description: "Short sentences")]
        s.memorySelected = "build"
        s.memoryDescription = SideText("How the app builds", revision: 1)
        s.memoryBody = SideText("scripts/build-app.sh Debug", revision: 1)
        s.scheduleTitle = "Fix the totals"
        var r = ChatScheduleRow()
        r.id = "s1"
        r.prompt = "Run the tests and say what failed"
        r.line = "Every 30 min · next 09:30"
        s.schedules = [r]
        return s
    }

    func testTheSheetsAskTheApp() {
        let store = ChatSurfaceStore()
        let s = self.sheets()
        let h = UIHarness(size: float2(760, 560)) {
            VStack {
                ChatPRSheet(sheets: s, store: store)
            }
        }
        h.settle()
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "Add a greeting" })
        let (done, actions) = self.asked(store, 2)
        h.all(TextField.self).first { $0.mounted && $0.prompt == "Base" }?.onTextChange?("develop")
        self.button(h, title: "Push and Create")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.field(Self.id, "pr.base", "develop"), .invoke(Self.id, "sheet/pr:create")])
    }

    func testTheMemorySheetConfirmsADelete() {
        let store = ChatSurfaceStore()
        let s = self.sheets()
        let h = UIHarness(size: float2(760, 500)) { ChatMemorySheet(sheets: s, store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("How the app builds"))
        s.memoryConfirm = true
        h.settle()
        let (done, actions) = self.asked(store, 1)
        self.button(h, label: "Delete Memory Now")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "sheet/memory:deleteConfirm")])
    }

    // MARK: Goldens

    private func golden(_ name: String, size: float2, _ make: @escaping () -> UIElement) {
        let h = UIHarness(size: size) { make() }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
    }

    private func paneGolden(_ name: String, _ pane: String) {
        let store = ChatSurfaceStore()
        let chat = self.chat(store, pane: pane)
        self.golden(name, size: float2(440, 640)) { CodingSideColumn(chat: chat, store: store) }
    }

    func testTheFilesPaneLooksAsRecorded() { self.paneGolden("side-files", "files") }
    func testTheChangesPaneLooksAsRecorded() { self.paneGolden("side-changes", "changes") }
    func testThePlansPaneLooksAsRecorded() { self.paneGolden("side-plans", "plans") }
    func testTheFlowPaneLooksAsRecorded() { self.paneGolden("side-flow", "flow") }

    func testTheSheetsLookAsRecorded() {
        let s = self.sheets()
        self.golden("chat-sheet-pr", size: float2(600, 560)) { ChatPRSheet(sheets: s, store: ChatSurfaceStore()) }
        self.golden("chat-sheet-memory", size: float2(740, 480)) { ChatMemorySheet(sheets: s, store: ChatSurfaceStore()) }
        self.golden("chat-sheet-schedule", size: float2(600, 420)) { ChatScheduleSheet(sheets: s, store: ChatSurfaceStore()) }
    }
}
