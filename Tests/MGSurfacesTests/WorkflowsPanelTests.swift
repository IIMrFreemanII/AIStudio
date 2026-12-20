import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The sidebar's Workflows panel, headless: the open workflows and the library from `WorkflowsModel` and the rows'
/// items, and what its clicks, buttons, menus, drags and drops ask the app to do.
@MainActor
final class WorkflowsPanelTests: XCTestCase {
    private static let root = "/Users/me/AIStudio/workflows"
    private static let tab1 = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0001"
    private static let tab2 = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0002"

    private func store() -> WorkflowsStore {
        let store = WorkflowsStore(model: WorkflowsModel())
        store.model.libraryEmpty = false
        func row(_ id: String, _ kind: String, _ name: String = "", depth: Int = 0) -> WorkflowRowItem {
            let r = WorkflowRowItem(id: id)
            r.kind = kind
            r.name = name
            r.depth = depth
            return r
        }
        let fox = row("open:" + Self.tab1, "open", "Fox at Sunrise")
        fox.selected = true
        fox.dirty = true
        fox.saved = true
        fox.canCloseOthers = true
        fox.help = Self.root + "/Fox at Sunrise.json"
        let untitled = row("open:" + Self.tab2, "open", "Untitled 2")
        untitled.running = true
        untitled.canCloseOthers = true
        untitled.help = "Not saved yet"
        let portraits = row("folder:" + Self.root + "/Portraits", "folder", "Portraits")
        portraits.expanded = true
        let inside = row("wf:" + Self.root + "/Portraits/Studio Light.json", "workflow", "Studio Light", depth: 1)
        let old = row("folder:" + Self.root + "/Old", "folder", "Old")
        let saved = row("wf:" + Self.root + "/Fox at Sunrise.json", "workflow", "Fox at Sunrise")
        saved.isOpen = true
        saved.selected = true
        store.setRows([row("header", "header"), fox, untitled, row("divider", "divider"), portraits, inside, old, saved])
        store.setFolders(root: Self.root, [("Portraits", Self.root + "/Portraits"), ("Old", Self.root + "/Old")])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func iconButton(_ h: UIHarness, _ help: String) -> Button? {
        h.all(Button.self).first { $0.mounted && $0.nearestAncestor(HelpElement.self)?.text == help }
    }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    private func listRow<T: UIElement>(_ h: UIHarness, _ name: String, _ kind: T.Type) -> ListRow? {
        self.allTexts(h).first { $0.text == name && $0.nearestAncestor(T.self) != nil }?.nearestAncestor(ListRow.self)
    }

    private func asked(_ store: WorkflowsStore, _ count: Int) -> (XCTestExpectation, () -> [WorkflowsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [WorkflowsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testItShowsTheOpenWorkflowsAndTheLibrary() {
        let h = UIHarness(size: float2(270, 500)) { WorkflowsPanel(store: self.store()) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Workflows", "OPEN", "Fox at Sunrise", "Untitled 2", "Portraits", "Studio Light", "Old"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(shown.filter { $0 == "Fox at Sunrise" }.count, 2, "open, and in the library")
        for help in ["New folder", "Open the workflows folder in Finder", "Refresh",
                     "New workflow from a preset (⌘N); ⌘T for a blank text-to-image workflow", "Unsaved changes", "Open"] {
            XCTAssertTrue(h.all(HelpElement.self).contains { $0.mounted && $0.text == help }, help)
        }
        XCTAssertEqual(h.all(AnimatedIcon.self).filter(\.mounted).count, 1, "the running workflow's spinner")
        XCTAssertFalse(shown.contains { $0.hasPrefix("Saved workflows appear here") })
    }

    func testClicksButtonsMenusAndDropsAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 9)
        let h = UIHarness(size: float2(270, 500)) { WorkflowsPanel(store: store) }
        h.settle()
        self.iconButton(h, "New folder")?.action?()
        self.iconButton(h, "New workflow from a preset (⌘N); ⌘T for a blank text-to-image workflow")?.action?()
        self.listRow(h, "Untitled 2", OpenWorkflowRow.self)?.action?()
        self.listRow(h, "Portraits", WorkflowFolderRow.self)?.action?()
        // A saved workflow opens on a click's release.
        let saved = h.all(SavedWorkflowRow.self).first { $0.mounted && $0.item.name == "Fox at Sunrise" }!
        let foxRow = h.all(DraggableElement.self).first { $0.mounted && $0.nearestAncestor(SavedWorkflowRow.self) === saved }!
        h.click(at: foxRow.hitPosition + foxRow.hitSize * 0.5)
        h.first(OpenWorkflowRow.self)?.close()

        // A saved workflow dragged onto a folder moves there.
        let studio = h.all(DraggableElement.self).first { $0.mounted && $0.nearestAncestor(SavedWorkflowRow.self)?.item.name == "Studio Light" }!
        let old = h.all(DropDestinationBase.self).first { $0.mounted && $0.nearestAncestor(WorkflowFolderRow.self)?.item.name == "Old" }!
        h.drag(from: studio.hitPosition + studio.hitSize * 0.5, to: old.position + old.size * 0.5)
        // Workflows dropped from Finder move into the library's top.
        h.dropExternal([.file(URL(fileURLWithPath: "/tmp/Night.json")), .file(URL(fileURLWithPath: "/tmp/notes.txt"))],
                       at: float2(135, 420))
        // A workflow's Move to menu: the top, then each folder.
        let moves = SavedWorkflowRow.moveEntries(store, Self.root + "/Fox at Sunrise.json").compactMap { $0 as? MenuItem }
        XCTAssertEqual(moves.count, 3)
        moves[2].action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [
            .newFolder(nil), .newFromPreset, .activate(Self.tab2), .toggleFolder(Self.root + "/Portraits"),
            .open(Self.root + "/Fox at Sunrise.json"), .close(Self.tab1),
            .move(Self.root + "/Portraits/Studio Light.json", to: Self.root + "/Old"),
            .moveToTop([URL(fileURLWithPath: "/tmp/Night.json")]),
            .move(Self.root + "/Fox at Sunrise.json", to: Self.root + "/Old"),
        ])
    }

    func testTheMenus() {
        let store = self.store()
        let h = UIHarness(size: float2(270, 500)) { WorkflowsPanel(store: store) }
        h.settle()
        func items(_ menu: [UIElement]) -> [MenuItem] { menu.compactMap { $0 as? MenuItem } }
        let open = h.all(OpenWorkflowRow.self).filter(\.mounted)
        XCTAssertEqual(items(open[0].menuEntries()).count, 5, "Close, Close Others, Save, Duplicate, Reveal in Finder")
        XCTAssertEqual(items(open[1].menuEntries()).count, 4, "an unsaved one has no Reveal in Finder")
        let folder = h.all(WorkflowFolderRow.self).first { $0.mounted }!
        XCTAssertEqual(items(folder.menuEntries()).count, 4, "New Folder Inside, Rename, Reveal, Trash")
        let saved = h.all(SavedWorkflowRow.self).first { $0.mounted }!
        XCTAssertEqual(saved.menuEntries().filter { $0 is Submenu }.count, 1, "Move to")
        XCTAssertEqual(items(saved.menuEntries()).count, 5)
    }

    func testTheRenameSheetNeedsAName() {
        let store = self.store()
        store.model.renameShown = true
        store.model.renameTitle = "Rename “Old”"
        let h = UIHarness(size: float2(360, 160)) { WorkflowRenameSheet(store: store) }
        XCTAssertTrue(self.texts(h).contains("Rename “Old”"))
        XCTAssertTrue(self.button(h, "Rename")?.isDisabled ?? false)
        store.model.renameDraft = "Archive"
        h.settle()
        let (done, actions) = self.asked(store, 1)
        self.button(h, "Rename")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.confirmRename])
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(270, 420)) { WorkflowsPanel(store: self.store()) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        // The running workflow's spinner turns: hold the clock still for the picture.
        h.settle()
        assertSnapshot(h.snapshot(), named: "workflows-panel-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "workflows-panel-dark", testCase: self)
    }
}
