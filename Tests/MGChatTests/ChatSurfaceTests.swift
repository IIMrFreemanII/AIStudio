import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import MGSurfaces
import XCTest

/// The MetalGraphics chat, headless, from fixture chats: the rows the bridge writes (a long reply, every tool card's
/// state, a permission, a question, a plan, a streaming turn) and the composer, and what their buttons ask the app.
@MainActor
final class ChatSurfaceTests: XCTestCase {
    private static let id = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0101"

    private func row(_ id: String, _ kind: ChatRowData.Kind, gap: Float = 0, _ fill: (inout ChatRowData) -> Void) -> ChatRowItem {
        let item = ChatRowItem(id: id)
        var d = ChatRowData(kind: kind)
        d.gap = gap
        fill(&d)
        item.data = d
        return item
    }

    private func chat(_ store: ChatSurfaceStore, rows: [ChatRowItem], streaming: Bool = false) -> ChatSurfaceChat {
        let chat = store.chat(Self.id)
        let m = chat.model
        var h = ChatHeaderData()
        h.modelTitle = "Gemma 3 27B"
        h.engine = "Ready · $1.10/h"
        h.engineState = "ready"
        h.items = [ChatHeaderItem(id: "branch", title: "main ↑2", symbol: "arrow.triangle.branch", menu: [.item("Show Changes", "x")])]
        h.cost = "$0.04"
        m.header = h
        var c = ChatComposerData()
        c.placeholder = "Ask the agent to change something in AIStudio…  (/ for skills, @ for files)"
        c.modeTitle = "Ask"
        c.modeSymbol = "lock.shield"
        c.modeMenu = [.item("Ask", "mode/0", checked: true), .item("Plan", "mode/1")]
        c.effortTitle = "Default"
        c.effortMenu = [.header("Thinking effort"), .item("Model's default", "e/0", checked: true)]
        c.contextShare = 0.42
        c.contextText = "42%"
        c.contextHelp = "Context: 55K of 131K tokens."
        c.running = streaming
        c.canDictate = true
        m.composer = c
        chat.setRows(rows)
        return chat
    }

    private func turns() -> [ChatRowItem] {
        let answer = """
        ## The plan

        Here is a **structured** approach with `concrete` steps:

        1. Read the notes and write a summary.
        2. Link it to [the docs](https://example.com).

        ```swift
        let value = compute(step: 1)
        ```

        | Option | Cost |
        |---|---|
        | One | $10 |
        """
        return [
            row("t:u1", .user) { d in
                d.title = "You"
                d.text = "How should I structure the plan, and what are the trade-offs?"
                d.buttons = [ChatButtonSpec("Edit Message", action: "edit:u1", symbol: "pencil", style: .icon)]
            },
            row("t:r1", .reply, gap: 18) { d in
                d.title = "gemma-3-27b"
                d.text = answer
                d.thinking = "The user wants a plan with steps."
                d.thinkingSummary = "Thought for 3 s"
            },
            row("t:r1#foot", .foot, gap: 8) { d in
                d.buttons = [ChatButtonSpec("Regenerate", action: "regenerate:r1", symbol: "arrow.clockwise", style: .icon)]
                d.stats = "gemma-3-27b · 42 tok/s · 310 tokens"
                d.latest = true
            },
        ]
    }

    private func steps() -> [ChatRowItem] {
        [
            row("t:u2", .user) { d in d.title = "You"; d.text = "Fix the failing test." },
            row("t:r2", .reply, gap: 18) { d in d.title = "agent"; d.text = "Looking at the test first." },
            row("t:r2#looks:l1", .looks, gap: 8) { d in
                d.title = "Read 3 files, searched 1 pattern"
                d.status = "done"
                d.toggleAction = "toggle:looks:l1"
            },
            row("t:r2#step:e1", .step, gap: 2) { d in
                d.turn = "e1"; d.name = "edit_file"; d.title = "Edit Tests.swift"; d.status = "done"
                d.added = 2; d.removed = 1; d.diffTitle = "Tests.swift"
                d.diff = [DiffLine(kind: .hunk, text: "@@ -1,3 +1,4 @@"), DiffLine(kind: .context, text: "func test() {", oldLine: 1, newLine: 1),
                          DiffLine(kind: .removed, text: "  XCTAssertEqual(a, 1)", oldLine: 2),
                          DiffLine(kind: .added, text: "  XCTAssertEqual(a, 2)", newLine: 2), DiffLine(kind: .added, text: "  XCTAssertTrue(b)", newLine: 3)]
            },
            row("t:r2#step:c1", .step, gap: 2) { d in
                d.turn = "c1"; d.name = "run_command"; d.title = "Run swift test"; d.status = "running"
                d.lines = ["Building for debugging...", "[12/40] Compiling App", "Test Suite 'All tests' started"]; d.linesMono = true
                d.moreTitle = "+12 lines"
                d.toggleAction = "tool:c1"
            },
            row("t:r2#step:f1", .step, gap: 2) { d in
                d.turn = "f1"; d.name = "web_fetch"; d.title = "Fetch example.com"; d.status = "failed"; d.resultLine = "HTTP 404"; d.failed = true
            },
            row("t:r2#step:d1", .step, gap: 2) { d in
                d.turn = "d1"; d.name = "run_command"; d.title = "Run rm -rf build"; d.status = "denied"; d.resultLine = "Not allowed"
            },
            row("t:r2#step:p1", .step, gap: 2) { d in
                d.turn = "p1"; d.name = "run_command"; d.title = "Run git push"; d.status = "waiting"; d.asking = true
                d.permissionQuestion = "Run this command?"
                d.permissionNotes = [ChatNotice("This is outside the project folder.")]
                d.permissionAlways = "Always Allow “git push”"
            },
        ]
    }

    private func cards() -> [ChatRowItem] {
        [
            row("t:q#step:q1", .step) { d in
                d.turn = "q1"; d.name = "ask_user"; d.title = "Which database?"; d.status = "running"; d.asking = true
                d.questions = [ChatQuestionSpec(header: "Storage", question: "Which database should it use?", multiSelect: false,
                                                options: [ChoiceOption("SQLite", description: "A file beside the app"), ChoiceOption("Postgres")])]
            },
            row("t:q#step:x1", .step, gap: 8) { d in
                d.turn = "x1"; d.name = "exit_plan"; d.status = "running"; d.asking = true
                d.plan = "1. Add the table.\n2. Migrate the data.\n3. Remove the old code."
                d.planOpen = "plan:open:x1"
            },
            row("t:q#step:t1", .step, gap: 8) { d in
                d.turn = "t1"; d.name = "todo_write"; d.title = "Updated tasks"
                d.todos = [PlanItem("Add the table", status: .completed), PlanItem("Migrate the data", status: .inProgress), PlanItem("Remove the old code")]
            },
        ]
    }

    private func streaming() -> [ChatRowItem] {
        [
            row("t:u3", .user) { d in d.title = "You"; d.text = "Write a haiku." },
            row("t:r3", .reply, gap: 18) { d in d.title = "gemma-3-27b"; d.streaming = true },
            row("status", .status, gap: 14) { d in
                d.title = "Waiting for a GPU…"; d.detail = "0:42"
                d.text = "Tasks"; d.todos = [PlanItem("Write it", status: .inProgress), PlanItem("Check the syllables")]
            },
        ]
    }

    private func surface(_ store: ChatSurfaceStore, _ rows: [ChatRowItem], streaming: Bool = false, size: float2 = float2(760, 720)) -> (UIHarness, ChatSurfaceChat) {
        let chat = self.chat(store, rows: rows, streaming: streaming)
        let h = UIHarness(size: size) { ChatSurface(chat: chat, store: store) }
        h.settle()
        return (h, chat)
    }

    private func button(_ h: UIHarness, _ title: String) -> Button? {
        (h.all(Text.self) + h.overlayAll(Text.self)).first { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
    }

    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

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

    // MARK: What it shows

    func testItShowsTheHeaderTheTurnsAndTheComposer() {
        let (h, _) = self.surface(ChatSurfaceStore(), self.turns())
        let shown = self.texts(h)
        for text in ["Gemma 3 27B", "Ready · $1.10/h", "main ↑2", "$0.04", "You", "How should I structure the plan, and what are the trade-offs?",
                     "gemma-3-27b", "The plan", "gemma-3-27b · 42 tok/s · 310 tokens", "Ask", "Default", "42%", "Send"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertNotNil(h.first(ChatTranscript<ModelsRowID>.self))
        XCTAssertNotNil(h.all(TextEditor.self).first { $0.label == "Message" })
    }

    func testEveryToolCardState() {
        let (h, _) = self.surface(ChatSurfaceStore(), self.steps())
        let cards = h.all(ToolCallCard.self).filter(\.mounted)
        XCTAssertEqual(cards.map(\.status), [.succeeded, .running, .failed, .denied, .waiting])
        let shown = self.texts(h)
        for text in ["Read 3 files, searched 1 pattern", "+2", "−1", "Tests.swift", "[12/40] Compiling App", "HTTP 404",
                     "Run this command?", "This is outside the project folder.", "Always Allow “git push”", "Deny"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(DiffView.self).filter(\.mounted).count, 1)
    }

    func testTheEmptyStateAndItsSuggestions() {
        let store = ChatSurfaceStore()
        let chat = self.chat(store, rows: [])
        var e = ChatEmptyData()
        e.shown = true
        e.title = "Graph Helper"
        e.message = "It reads this workflow."
        e.suggestions = ["Explain what this workflow does"]
        chat.model.empty = e
        let h = UIHarness(size: float2(420, 600)) { ChatSurface(chat: chat, store: store, compact: true) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Graph Helper"))
        let (done, actions) = self.asked(store, 1)
        self.button(h, "Explain what this workflow does")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "suggest:0")])
    }

    // MARK: Streaming

    func testAStreamingReplyUpdatesOnlyItsMarkdown() {
        let store = ChatSurfaceStore()
        let rows = self.turns()
        let (h, _) = self.surface(store, rows)
        let reply = h.all(ReplyRowView.self).first { $0.mounted }!
        let markdown = h.all(MarkdownText.self).first { $0.mounted && $0.markdown.hasPrefix("## The plan") }!
        let user = h.all(UserRowView.self).first { $0.mounted }!
        let userChild = user.child
        var d = rows[1].data
        d.text += "\n\nAnd one more line."
        rows[1].data = d
        h.settle()
        XCTAssertTrue(h.all(ReplyRowView.self).first { $0.mounted } === reply, "the row is kept")
        XCTAssertTrue(h.all(MarkdownText.self).contains { $0 === markdown && $0.mounted }, "its Markdown is updated in place")
        XCTAssertTrue(markdown.markdown.hasSuffix("And one more line."))
        XCTAssertTrue(user.child === userChild, "the other rows are not touched")
    }

    func testRunComesOnlyWhenAStreamedFenceCloses() {
        let store = ChatSurfaceStore()
        func reply(_ text: String) -> ChatRowData {
            var d = ChatRowData(kind: .reply)
            d.title = "Agent"
            d.text = text
            d.runsCode = true
            d.closedCodeBlocks = ChatRowData.closedCodeBlocks(in: text)
            return d
        }
        let open = "Run this:\n\n```bash\necho half-writ"
        XCTAssertEqual(ChatRowData.closedCodeBlocks(in: open), 0)
        XCTAssertEqual(ChatRowData.closedCodeBlocks(in: open + "\n```\n\n```python\nprint(1)\n```"), 2)
        let rows = [self.row("t:r", .reply) { $0 = reply(open) }]
        let (h, _) = self.surface(store, rows)
        func runs() -> Int {
            let labels: [Text] = h.all(Text.self).filter { $0.mounted && $0.text == "Run" }
            return labels.filter { $0.nearestAncestor(MarkdownText.self) != nil }.count
        }
        XCTAssertEqual(runs(), 0, "a fence still being written has no Run")
        rows[0].data = reply(open + "\n```")
        h.settle()
        XCTAssertEqual(runs(), 1, "the closed fence has Run")
    }

    func testRowsAppendedWhileStreamingAreInserted() {
        let store = ChatSurfaceStore()
        let rows = self.streaming()
        let (h, chat) = self.surface(store, rows, streaming: true)
        XCTAssertTrue(h.all(ChatMessage.self).contains { $0.mounted && $0.isStreaming }, "the reply with no text yet shows the typing dots")
        XCTAssertTrue(self.texts(h).contains("Waiting for a GPU…"))
        let more = self.row("t:r3#step:s1", .step, gap: 2) { d in d.turn = "s1"; d.name = "read_file"; d.title = "Read Notes.md"; d.status = "running" }
        chat.setRows(rows + [more])
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Read Notes.md"))
        XCTAssertEqual(h.first(ChatTranscript<ModelsRowID>.self)?.rowCount, 4)
    }

    // MARK: What it asks

    func testCardsAskTheApp() {
        let store = ChatSurfaceStore()
        let (h, _) = self.surface(store, self.steps() + self.cards(), size: float2(760, 2400))
        let (done, actions) = self.asked(store, 5)
        func button(_ title: String) -> Button? { self.button(h, title) }
        button("Allow")?.action?()
        button("Always Allow “git push”")?.action?()
        button("Approve, Auto-accept Edits")?.action?()
        button("Skip")?.action?()
        button("+12 lines")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.invoke(Self.id, "permission:allow"), .invoke(Self.id, "permission:always"),
                                   .invoke(Self.id, "plan:acceptEdits"), .answer(Self.id, "q1", []), .invoke(Self.id, "tool:c1")])
    }

    func testTheComposerSendsAndStops() {
        let store = ChatSurfaceStore()
        let (h, _) = self.surface(store, self.streaming(), streaming: true)
        let editor = h.all(TextEditor.self).first { $0.label == "Message" }!
        editor.focus()
        h.settle()
        var got: [ChatAction] = []
        store.setActions(perform: { got.append($0) })
        h.type("Hi")
        h.settle()
        self.button(h, "Send")?.action?()
        self.button(h, "Stop")?.action?()
        let deadline = Date().addingTimeInterval(2)
        while !(got.contains(.send(Self.id)) && got.contains(.stop(Self.id))), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(got.contains(.draft(Self.id, "Hi")), "the draft goes to main: \(got)")
        XCTAssertTrue(got.contains(.send(Self.id)))
        XCTAssertTrue(got.contains(.stop(Self.id)))
    }

    func testAMainSideDraftReachesTheField() {
        let store = ChatSurfaceStore()
        let (h, chat) = self.surface(store, self.turns())
        var c = chat.model.composer
        c.draft = "/compact "
        c.draftRevision += 1
        c.suggestions = [ChatSuggestionSpec(label: "/compact", detail: "Summarize the conversation", draft: "/compact ")]
        chat.model.composer = c
        h.settle()
        XCTAssertEqual(h.all(TextEditor.self).first { $0.label == "Message" }?.document.string, "/compact ")
        XCTAssertTrue(self.texts(h).contains("/compact"), "the suggestions show")
    }

    // MARK: Kept chats

    func testKeptChatsStayBuiltAndHidden() {
        let store = ChatSurfaceStore()
        let a = store.chat("A")
        let b = store.chat("B")
        a.model.header.modelTitle = "Model A"
        b.model.header.modelTitle = "Model B"
        store.centre.kept = ["A", "B"]
        store.centre.front = "A"
        let slot = ChatSlotView(slot: store.centre, store: store)
        let h = UIHarness(size: float2(700, 500)) { slot }
        h.settle()
        let surfaceA = slot.surface("A")!
        let surfaceB = slot.surface("B")!
        func hidden(_ s: ChatSurface) -> Bool { s.nearestAncestor(ChatKeepAlive.self).map { $0.isHidden && $0.frozen } ?? false }
        XCTAssertFalse(hidden(surfaceA))
        XCTAssertTrue(hidden(surfaceB), "kept, not drawn, not laid out")
        store.centre.front = "B"
        h.settle()
        XCTAssertTrue(slot.surface("B") === surfaceB, "a switch to a kept chat builds nothing")
        XCTAssertTrue(hidden(surfaceA))
        XCTAssertFalse(hidden(surfaceB))
        store.centre.kept = ["B"]
        h.settle()
        XCTAssertNil(slot.surface("A"), "a chat no longer kept goes")
    }

    // MARK: Goldens

    private func golden(_ name: String, _ rows: [ChatRowItem], streaming: Bool = false, size: float2 = float2(760, 720),
                        composer: ((inout ChatComposerData) -> Void)? = nil) {
        let store = ChatSurfaceStore()
        let chat = self.chat(store, rows: rows, streaming: streaming)
        if let composer { composer(&chat.model.composer) }
        let h = UIHarness(size: size) { ChatSurface(chat: chat, store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
    }

    func testALongReplyLooksAsRecorded() { self.golden("chat-long-reply", self.turns()) }
    func testToolCardsLookAsRecorded() { self.golden("chat-tool-cards", self.steps(), size: float2(760, 900)) }
    func testAQuestionAPlanAndToDosLookAsRecorded() { self.golden("chat-question-plan", self.cards(), size: float2(760, 900)) }
    func testAStreamingTurnLooksAsRecorded() { self.golden("chat-streaming", self.streaming(), streaming: true, size: float2(760, 520)) }

    /// Widgets (`show_widget`): one built (its buttons), one still building, one failed.
    private func widgets() -> [ChatRowItem] {
        [
            row("t:r9", .reply) { d in d.title = "agent"; d.text = "Here is a slider for the strength." },
            row("t:r9#step:w1", .step, gap: 8) { d in
                d.kind = .widget; d.turn = "w1"; d.name = "show_widget"; d.title = "LoRA Strength"; d.status = "done"
                d.buttons = [ChatButtonSpec("Expand", action: "widget:expand:w1", symbol: "arrow.up.left.and.arrow.down.right", help: "Open in its own window", style: .icon),
                             ChatButtonSpec("Reload", action: "widget:reload:w1", symbol: "arrow.clockwise", help: "Reload", style: .icon),
                             ChatButtonSpec("Copy HTML", action: "widget:copy:w1", symbol: "doc.on.doc", help: "Copy the HTML", style: .icon),
                             ChatButtonSpec("Save", action: "widget:save:w1", symbol: "square.and.arrow.down", help: "Save as a web page", style: .icon)]
            },
            row("t:r9#step:w2", .step, gap: 8) { d in d.kind = .widget; d.turn = "w2"; d.name = "show_widget"; d.title = "Chart"; d.status = "running" },
            row("t:r9#step:w3", .step, gap: 8) { d in
                d.kind = .widget; d.turn = "w3"; d.name = "show_widget"; d.title = "Broken"; d.status = "done"; d.failed = true
                d.text = "The widget's HTML is empty."
            },
        ]
    }

    func testWidgetCardsShowTheirStateAndAskTheApp() {
        let store = ChatSurfaceStore()
        let (h, _) = self.surface(store, self.widgets(), size: float2(760, 900))
        let shown = self.texts(h)
        for text in ["LoRA Strength", "Interactive widget", "Chart", "Building the widget…", "Broken", "The widget's HTML is empty."] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        let (done, actions) = self.asked(store, 4)
        for label in ["Expand", "Reload", "Copy HTML", "Save"] {
            h.all(Button.self).first { $0.mounted && $0.accessibilityLabel == label }?.action?()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), ["expand", "reload", "copy", "save"].map { .invoke(Self.id, "widget:\($0):w1") })
    }

    /// A group chat: two characters answering in turn, each reply titled with its speaker (the snapshot tool's 61c).
    private func group() -> [ChatRowItem] {
        [
            row("t:g1", .user) { d in d.title = "You"; d.text = "Hi you two! What are you both up to tonight?" },
            row("t:g2", .reply, gap: 18) { d in d.title = "Mia"; d.text = "Closing up the café, then painting till late. Want to swing by?" },
            row("t:g3", .reply, gap: 18) { d in d.title = "Theo"; d.text = "Sketching a library façade. Mia, save me a cup too." },
            row("t:g4", .user, gap: 18) { d in d.title = "You"; d.text = "Theo, what's the library like?" },
            row("t:g5", .reply, gap: 18) { d in d.title = "Theo"; d.text = "Brutalist, all concrete fins. Ugly in daylight, gorgeous at dusk." },
        ]
    }

    func testAGroupChatLooksAsRecorded() { self.golden("chat-group", self.group(), size: float2(760, 620)) }

    func testWidgetCardsLookAsRecorded() { self.golden("chat-widgets", self.widgets(), size: float2(760, 520)) }

    func testTheComposerWithSuggestionsLooksAsRecorded() {
        self.golden("chat-composer-suggestions", [], size: float2(760, 420)) { c in
            c.draft = "/c"
            c.draftRevision = 1
            c.suggestions = [ChatSuggestionSpec(label: "/compact", detail: "Summarize the conversation to free up context", draft: "/compact "),
                             ChatSuggestionSpec(label: "/commit", detail: "Commit the changes with a message", draft: "/commit ")]
            c.quoteTitle = "Replying to the reply"
            c.quoteText = "Here is a structured approach with concrete steps."
            c.notices = [ChatNotice("This model can't see images or videos: they're left out of what it gets.")]
        }
    }
}
