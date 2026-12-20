import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import XCTest

/// The sidebar's Sessions panel, headless: groups and sessions from `SessionsModel` and the rows' items, and what its
/// clicks, buttons and menus ask the app to do.
@MainActor
final class SessionsPanelTests: XCTestCase {
    private static let fix = UUID(uuidString: "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0001")!
    private static let tests = UUID(uuidString: "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0002")!
    private static let essay = UUID(uuidString: "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0003")!

    private func store() -> SessionsStore {
        let store = SessionsStore(model: SessionsModel())
        store.model.empty = false
        store.model.newProject = "AIStudio"
        store.model.newHelp = "New coding session in AIStudio (⇧⌥⌘N picks a folder)"
        func group(_ key: String, _ title: String, _ icon: String, count: Int, open: Bool = true) -> SessionRowItem {
            let g = SessionRowItem(id: "group:" + key)
            g.kind = "group"
            g.title = title
            g.icon = icon
            g.count = count
            g.open = open
            g.canNew = key.hasPrefix("project:")
            return g
        }
        func session(_ id: UUID, _ title: String, status: String = "idle", depth: Int = 0) -> SessionRowItem {
            let s = SessionRowItem(id: "session:" + id.uuidString)
            s.title = title
            s.icon = "chevron.left.forwardslash.chevron.right"
            s.status = status
            s.depth = depth
            s.ago = "5m"
            s.help = title
            return s
        }
        let fix = session(Self.fix, "Fix the welcome page", status: "working")
        fix.active = true
        fix.todos = "2/5"
        fix.branch = true
        fix.stoppable = true
        let tests = session(Self.tests, "Write the tests", status: "unread", depth: 1)
        let essay = session(Self.essay, "An essay on light")
        essay.icon = "bubble.left"
        essay.pinned = true
        store.setRows([group("project:/Users/me/AIStudio", "AIStudio", "folder", count: 2), fix, tests,
                       group("chats", "Chats", "bubble.left", count: 1), essay,
                       group("archived", "Archived", "archivebox", count: 3, open: false)])
        store.setRecentProjects([("AIStudio", "/Users/me/AIStudio"), ("Renderer", "/Users/me/Renderer")])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func help(_ h: UIHarness, _ text: String) -> Bool { h.all(HelpElement.self).contains { $0.mounted && $0.text == text } }

    private func asked(_ store: SessionsStore, _ count: Int) -> (XCTestExpectation, () -> [SessionsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [SessionsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testItShowsTheGroupsAndTheirSessions() {
        let h = UIHarness(size: float2(280, 420)) { SessionsPanel(store: self.store()) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Sessions", "New session", "AIStudio", "Fix the welcome page", "Write the tests", "Chats",
                     "An essay on light", "Archived", "3", "2/5", "5m"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("2"), "an open group shows no count")
        XCTAssertTrue(self.help(h, "New coding session in AIStudio (⇧⌥⌘N picks a folder)"))
        XCTAssertTrue(self.help(h, "New session in AIStudio"), "a project's group has its +")
        XCTAssertTrue(self.help(h, "New reply"), "an unread session's dot")
        XCTAssertEqual(h.all(SessionRow.self).filter(\.mounted).count, 3)
        func titleX(_ title: String) -> Float { self.allTexts(h).first { $0.text == title }!.position.x }
        XCTAssertGreaterThan(titleX("Write the tests"), titleX("Fix the welcome page") + 10, "a child sits under its parent")
    }

    func testTheEmptyPanelAndNoMatches() {
        let store = SessionsStore(model: SessionsModel())
        let h = UIHarness(size: float2(280, 300)) { SessionsPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Sessions with language models on your GPU server.") })
        store.model.empty = false
        store.model.noMatches = "No sessions match “zebra”."
        h.settle()
        XCTAssertTrue(self.texts(h).contains("No sessions match “zebra”."))
    }

    func testClicksButtonsAndMenusAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 9)
        let h = UIHarness(size: float2(280, 420)) { SessionsPanel(store: store) }
        h.settle()
        self.allTexts(h).first { $0.text == "New session" }?.nearestAncestor(Button.self)?.action?()
        h.all(SessionGroupRow.self).first { $0.mounted && $0.item.title == "Chats" }?.tapped()
        h.all(SessionGroupRow.self).first { $0.mounted && $0.item.title == "AIStudio" }?.newHere()
        let fix = h.all(SessionRow.self).first { $0.mounted && $0.item.title == "Fix the welcome page" }!
        fix.tapped()
        fix.togglePin()
        fix.toggleArchive()
        fix.rename()
        let more = SessionsPanel(store: store).newEntries().compactMap { $0 as? MenuItem }
        XCTAssertEqual(more.count, 6, "two recent projects, Choose a Folder, New Chat, New Character Chat, New Prompt Chat")
        more[1].action?()
        let menu = fix.menuEntries().compactMap { $0 as? MenuItem }
        menu.last?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [
            .newSession, .toggleGroup("chats"), .newInGroup("project:/Users/me/AIStudio"), .open(Self.fix),
            .setPinned(Self.fix, true), .setArchived(Self.fix, true), .rename(Self.fix),
            .newSessionIn("/Users/me/Renderer"), .delete(Self.fix),
        ])
    }

    func testTheMenusFollowTheSession() {
        let store = self.store()
        let h = UIHarness(size: float2(280, 420)) { SessionsPanel(store: store) }
        h.settle()
        func count(_ row: SessionRow) -> Int { row.menuEntries().compactMap { $0 as? MenuItem }.count }
        let rows = h.all(SessionRow.self).filter(\.mounted)
        XCTAssertEqual(count(rows[0]), 11, "working on a branch: Stop and the four worktree items")
        XCTAssertEqual(count(rows[2]), 6, "idle, no branch: Open, Rename, Unpin, Archive, Fork, Delete")
    }

    func testTheRenameSheetNeedsATitle() {
        let store = self.store()
        store.model.renameShown = true
        let h = UIHarness(size: float2(360, 160)) { SessionRenameSheet(store: store) }
        let rename = { self.allTexts(h).last { $0.text == "Rename" }?.nearestAncestor(Button.self) }
        XCTAssertTrue(rename()?.isDisabled ?? false)
        store.model.renameDraft = "Welcome page fix"
        h.settle()
        let (done, actions) = self.asked(store, 1)
        rename()?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.confirmRename])
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(280, 360)) { SessionsPanel(store: self.store()) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "sessions-panel-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "sessions-panel-dark", testCase: self)
    }
}
