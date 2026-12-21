import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
import MGChat
@testable import MGStudios
import MGSurfaces
import XCTest

/// The Studio agent's panel (phase 5.10), headless: the header, the plan card waiting and approved, the prompt card
/// folded and open, the gate bar, the pill, and the agent's chat on MGChat's surface with its steps' Put Back and Show
/// Where; and what their buttons ask the app (`studio:<action>` through the chat's store).
@MainActor
final class StudioPanelTests: XCTestCase {
    private static let id = "5D0C1D4E-2B0A-4C1E-9E61-1D9A0A9C0510"

    private func stores(empty: Bool = false) -> (StudioPanelStore, ChatSurfaceStore) {
        let store = StudioPanelStore()
        let chats = ChatSurfaceStore()
        StudioPanelView.registerParts(store, chats: chats)
        let m = store.model
        m.chatID = Self.id
        m.paceTitle = "Watchable"
        m.paceMenu = [.item("Fast", "studio:pace:fast"), .item("Watchable", "studio:pace:watchable", checked: true), .separator,
                      .item("Wander when idle", "studio:wander")]
        m.canNew = !empty
        m.state = empty ? "idle" : "working"
        let chat = chats.chat(Self.id)
        let cm = chat.model
        cm.kind = "studio"
        var h = ChatHeaderData()
        h.modelTitle = "Gemma 3 27B"
        h.engine = "Ready"
        h.engineState = "ready"
        cm.header = h
        cm.hasBar = true
        cm.barPart = "studio-bar"
        cm.hasGate = true
        cm.gatePart = "studio-gate"
        var c = ChatComposerData()
        c.placeholder = "Ask the agent to do something in AIStudio…"
        cm.composer = c
        if empty {
            var e = ChatEmptyData()
            e.shown = true
            e.symbol = "sparkles"
            e.title = "I can use AIStudio for you"
            e.message = "Make a movie from an idea, write prompts, make images, video and sound."
            e.suggestions = ["Open my latest movie and tell me what's left to do"]
            cm.empty = e
            return (store, chats)
        }
        let user = ChatRowItem(id: "t:u1")
        var u = ChatRowData(kind: .user)
        u.title = "You"
        u.text = "Make keyframes for shots 1 and 2, then review shot 1."
        user.data = u
        let step = ChatRowItem(id: "t:r1#step:c1")
        var s = ChatRowData(kind: .step)
        s.gap = 18
        s.turn = "c1"
        s.name = "movie_edit"
        s.title = "Typed shot 1's keyframe prompt"
        s.status = "done"
        s.resultLine = "Saved"
        s.buttons = [ChatButtonSpec("Put Back", action: "studio:revert:c1", symbol: "arrow.uturn.backward", style: .icon),
                     ChatButtonSpec("Show Where", action: "studio:revisit:c1", symbol: "scope", style: .icon)]
        step.data = s
        chat.setRows([user, step])
        return (store, chats)
    }

    private func waitingPlan() -> StudioPlanData {
        var p = StudioPlanData()
        p.shown = true
        p.waiting = true
        p.estimate = "≈ $0.06"
        p.progress = "0/3"
        var k1 = StudioTaskData(id: "k1", actor: 1, worker: "Mint", title: "Keyframe for shot 1")
        k1.detail = "Paid: keyframes (≈ $0.03)"
        var k2 = StudioTaskData(id: "k2", actor: 2, worker: "Ember", title: "Keyframe for shot 2")
        k2.detail = "Paid: keyframes (≈ $0.03)"
        var rev = StudioTaskData(id: "rev", actor: 3, worker: "Plum", title: "Review shot 1")
        rev.detail = "Review · After k1, k2"
        p.tasks = [k1, k2, rev]
        return p
    }

    private func approvedPlan() -> StudioPlanData {
        var p = self.waitingPlan()
        p.waiting = false
        p.progress = "1/3"
        p.tasks[0].status = "done"
        p.tasks[0].spent = "$0.03"
        p.tasks[0].open = true
        p.tasks[0].steps = [StudioTaskStep(id: "w1", title: "Ran keyframes for shot 1", status: "done", revisits: true)]
        p.tasks[1].status = "running"
        p.tasks[1].clock = "0:12"
        return p
    }

    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

    private func button(_ h: UIHarness, _ title: String) -> Button? {
        let byText = (h.all(Text.self) + h.overlayAll(Text.self)).first { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
        return byText ?? h.all(Button.self).first { $0.mounted && $0.accessibilityLabel == title }
    }

    private func asked(_ chats: ChatSurfaceStore, _ count: Int) -> (XCTestExpectation, () -> [ChatAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [ChatAction] = []
        chats.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testTheHeaderTheChatAndTheEmptyState() {
        let (store, chats) = self.stores(empty: true)
        let h = UIHarness(size: float2(380, 580)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Studio Agent", "Watchable", "Gemma 3 27B", "I can use AIStudio for you", "Open my latest movie and tell me what's left to do"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertNotNil(chats.anchorFrame("studio-header-icon", in: [Self.id]), "the architect's dock spot")
        XCTAssertNotNil(chats.anchorFrame("studio-pace", in: [Self.id]))
        XCTAssertTrue(self.button(h, "New Conversation")?.isDisabled == true, "New waits for a message")
    }

    func testThePlanCardWaitsThenTicks() {
        let (store, chats) = self.stores()
        store.model.plan = self.waitingPlan()
        let h = UIHarness(size: float2(380, 700)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        var shown = self.texts(h)
        for text in ["Plan: waiting for you", "≈ $0.06", "Mint", "Keyframe for shot 1", "Review · After k1, k2", "Approve", "Reject", "Change…"] {
            XCTAssertTrue(shown.contains(text), "waiting: shows \(text)")
        }
        XCTAssertNotNil(chats.anchorFrame("studio-plan-approve", in: [Self.id]))
        XCTAssertNotNil(chats.anchorFrame("studio-task-icon:k2", in: [Self.id]), "each worker's dock spot")
        store.model.plan.changing = true
        h.settle()
        XCTAssertNotNil(h.all(TextField.self).first { $0.mounted }, "Change… shows its field")
        store.model.plan = self.approvedPlan()
        h.settle()
        shown = self.texts(h)
        XCTAssertTrue(shown.contains("1/3") && shown.contains("$0.03") && shown.contains("0:12") && shown.contains("Ran keyframes for shot 1"))
        XCTAssertFalse(shown.contains("Approve"), "approved: a checklist")
    }

    func testButtonsAskTheApp() {
        let (store, chats) = self.stores()
        store.model.plan = self.waitingPlan()
        var g = StudioGateData()
        g.kind = "paused"
        g.text = "Paused because you used the window"
        store.model.gate = g
        let h = UIHarness(size: float2(380, 760)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        let (done, actions) = self.asked(chats, 6)
        for title in ["Approve", "Reject", "Resume", "Fold", "Put Back", "Show Where"] { self.button(h, title)?.action?() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), ["studio:plan:approve", "studio:plan:reject", "studio:resume", "studio:fold", "studio:revert:c1",
                                   "studio:revisit:c1"].map { .invoke(Self.id, $0) })
        XCTAssertNotNil(chats.anchorFrame("studio-resume", in: [Self.id]))
    }

    func testFoldedItIsThePill() {
        let (store, chats) = self.stores()
        store.model.folded = true
        store.model.pill = "Typing shot 1's keyframe prompt"
        store.model.streaming = true
        var g = StudioGateData()
        g.kind = "next"
        store.model.gate = g
        let h = UIHarness(size: float2(340, 52)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("Typing shot 1's keyframe prompt") && shown.contains("Next"))
        XCTAssertFalse(shown.contains("Gemma 3 27B"), "no chat while folded")
        XCTAssertNotNil(self.button(h, "Stop"))
        XCTAssertNotNil(chats.anchorFrame("studio-unfold", in: [Self.id]))
    }

    func testThePromptCardFoldedAndOpen() {
        let (store, chats) = self.stores()
        var p = StudioPromptData()
        p.shown = true
        p.spent = "$0.02"
        p.lines = [StudioPromptLine(actor: 0, label: "Architect", status: "Judging try 2…", passed: false, tries: "2 tries")]
        store.model.prompt = p
        let engine = store.engine(0)
        engine.run.status = "Judging try 2…"
        engine.run.hasChecklist = true
        engine.setChecklist(["one lighthouse", "dawn"], width: 320)
        let h = UIHarness(size: float2(380, 760)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Judging try 2…") && self.texts(h).contains("2 tries"))
        store.model.prompt.folded = false
        h.settle()
        XCTAssertTrue(self.texts(h).contains("one lighthouse"), "open: the run card's checklist")
        XCTAssertNotNil(chats.anchorFrame("studio-prompt-card", in: [Self.id]))
    }

    func testAtRestItDrawsNothing() {
        let (store, chats) = self.stores()
        store.model.plan = self.approvedPlan()
        let h = UIHarness(size: float2(380, 700)) { StudioPanelView(store: store, chats: chats) }
        h.settle()
        let renders = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, renders, "idle at rest")
    }

    // MARK: Goldens

    private func golden(_ name: String, size: float2 = float2(380, 720), empty: Bool = false, _ fill: (StudioPanelStore) -> Void) {
        let (store, chats) = self.stores(empty: empty)
        fill(store)
        let h = UIHarness(size: size) { StudioPanelView(store: store, chats: chats) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
    }

    func testTheEmptyPanelLooksAsRecorded() { self.golden("studio-panel-empty", size: float2(380, 580), empty: true) { _ in } }

    func testAWaitingPlanLooksAsRecorded() {
        self.golden("studio-panel-plan") { store in
            store.model.plan = self.waitingPlan()
            store.model.modelNote = "This model can't see images: it will ask you to check what it makes."
        }
    }

    func testAnApprovedPlanAndTheGateLookAsRecorded() {
        self.golden("studio-panel-working") { store in
            store.model.plan = self.approvedPlan()
            var p = StudioPromptData()
            p.shown = true
            p.spent = "$0.02"
            p.lines = [StudioPromptLine(actor: 0, label: "Architect", status: "Judging try 2…", passed: false, tries: "2 tries"),
                       StudioPromptLine(actor: 1, label: "Mint", status: "Done", passed: true, tries: "1 try")]
            store.model.prompt = p
            var g = StudioGateData()
            g.kind = "next"
            g.text = "Next: Mint · Typing shot 1's keyframe prompt"
            store.model.gate = g
        }
    }

    func testThePillLooksAsRecorded() {
        self.golden("studio-panel-pill", size: float2(340, 52)) { store in
            store.model.folded = true
            store.model.pill = "Paused"
            var g = StudioGateData()
            g.kind = "paused"
            store.model.gate = g
        }
    }
}
