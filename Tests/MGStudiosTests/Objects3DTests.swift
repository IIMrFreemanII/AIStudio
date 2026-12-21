import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The 3D Objects panel and the object's workspace, headless: the panel's rows and menu, the workspace's tools, bars,
/// forms and panel, what they ask, and the frames the Studio agent points at. The viewer's viewport is MGSurfaces'
/// flat placeholder here (no app made a viewport), so the goldens don't depend on the GPU's picture.
@MainActor
final class Objects3DTests: XCTestCase {
    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }

    private func asked(_ store: Objects3DStore, _ count: Int) -> (XCTestExpectation, () -> [Objects3DAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [Objects3DAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    private func looksAsRecorded(_ name: String, size: float2, _ make: @escaping () -> UIElement) {
        let h = UIHarness(size: size, make)
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
    }

    private static let first = "2C7B3E20-0000-4000-8000-000000000001"
    private static let second = "2C7B3E20-0000-4000-8000-000000000002"

    private func panelStore() -> Objects3DStore {
        let store = Objects3DStore()
        store.panel.empty = false
        let a = Object3DRowItem(id: Self.first)
        a.name = "Treasure Chest"
        a.detail = "3 versions"
        a.open = true
        a.active = true
        let b = Object3DRowItem(id: Self.second)
        b.name = "Lamp"
        b.detail = "No model yet"
        store.setList("objects", [Self.first, Self.second], items: [(Self.first, a), (Self.second, b)])
        return store
    }

    /// An object with two versions, a pin and pictures, as the bridge fills it (the chat column hidden: its chat is
    /// MGChat's, tested there).
    private func workspaceStore(version: Bool = true) -> Objects3DStore {
        let store = Objects3DStore()
        let ws = store.workspace
        ws.shown = true
        ws.name = "Treasure Chest"
        ws.askOverTitle = "Ask over $0.05"
        ws.askOverChoices = [MovieChoice(id: "0.05", title: "Ask over $0.05", checked: true)]
        ws.hasVersion = version
        ws.canMake = true
        ws.hasPicture = true
        ws.versionChip = "v2"
        ws.caption = "v2 · Quad remesh, about 600 quads · 612 quads · 32 × 41 × 28 cm"
        ws.brief = "a weathered wooden treasure chest, game prop"
        ws.spent = "Spent so far: $0.12"
        ws.referencesEmpty = true
        ws.conceptsEmpty = false
        ws.hasViewSource = true
        ws.multiViewHint = "Add side views in Views to use this"
        ws.pinsEmpty = false
        let concept = Object3DTileItem(id: "concepts:c1")
        concept.key = "c1"
        concept.chosen = true
        store.setList("concepts", ["row:concepts:concepts:c1"], items: [("concepts:c1", concept)])
        let views = ["front", "left", "back", "right"].map { side -> (String, AnyObject) in
            let item = Object3DTileItem(id: "view:" + side)
            item.key = side
            item.title = side.capitalized
            return ("view:" + side, item)
        }
        store.setList("views", views.map(\.0), items: views)
        let versions = [1, 2].map { n -> (String, AnyObject) in
            let item = Object3DTileItem(id: "version:\(n)")
            item.index = n
            item.title = "v\(n)"
            item.chosen = n == 2
            return ("version:\(n)", item)
        }
        store.setList("versions", versions.map(\.0), items: versions)
        let props = [("Quads", "612"), ("Vertices", "614"), ("Size", "32 × 41 × 28 cm")].map { title, value -> (String, AnyObject) in
            let item = Object3DTileItem(id: "prop:" + title)
            item.title = title
            item.detail = value
            return ("prop:" + title, item)
        }
        store.setList("properties", props.map(\.0), items: props)
        let pin = Object3DPinItem(id: "p1")
        pin.note = "handle melted"
        store.setList("pins", ["pin:p1"], items: [("pin:p1", pin)])
        return store
    }

    func testThePanelListsTheObjectsAndAsksTheApp() throws {
        let store = self.panelStore()
        let (done, actions) = self.asked(store, 2)
        let h = UIHarness(size: float2(270, 400)) { Objects3DPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Treasure Chest") && self.texts(h).contains("No model yet"))
        XCTAssertNotNil(store.frame("objects-new"))
        XCTAssertNotNil(store.frame("object-row:Lamp"))
        let lamp = try XCTUnwrap(self.allTexts(h).first { $0.text == "Lamp" })
        h.click(at: lamp.position + lamp.getSize() / 2)
        let new = try XCTUnwrap(h.all(Button.self).first { $0.mounted && $0.accessibilityLabel == "New 3D Object" })
        new.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(Set(actions().map { "\($0)" }), Set(["\(Objects3DAction.open(Self.second))", "\(Objects3DAction.newObject)"]))
    }

    func testTheWorkspaceShowsItsToolsViewerAndPanel() {
        let store = self.workspaceStore()
        let h = UIHarness(size: float2(1280, 800)) { Object3DWorkspace(store: store) }
        h.settle()
        for title in ["Adjust…", "Quads…", "Pivot", "Pin", "Loops", "Detail", "Retopo", "Compare", "Export", "Lighting", "Inspect",
                      "v2", "Make 3D…", "Redo Texture…", "Make Views…", "Multi-view", "ABOUT", "CONCEPTS", "VIEWS", "VERSIONS", "PINS"] {
            XCTAssertTrue(self.texts(h).contains(title), title)
        }
        for name in ["object3d-view", "object3d-viewer", "object3d-adjust", "object3d-pin-toggle", "object3d-compare", "object3d-export",
                     "object3d-panel", "object3d-views", "object3d-make", "object3d-version:1", "object3d-concept:0", "object3d-pin:0",
                     "object3d-ask-over"] {
            XCTAssertNotNil(store.frame(name), name)
        }
        XCTAssertNil(store.frame("object3d-chat"), "no chat column without a chat")
    }

    func testTheToolsAndTheBarsAskTheApp() throws {
        let store = self.workspaceStore()
        store.workspace.guideMode = true
        store.workspace.guidePoints = 3
        store.workspace.guideText = "Click the model to draw a loop · 3 points"
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(1280, 800)) { Object3DWorkspace(store: store) }
        h.settle()
        try XCTUnwrap(self.button(h, "Pin")).action?()
        try XCTUnwrap(self.button(h, "Close Loop")).action?()
        try XCTUnwrap(self.button(h, "Adjust…")).action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.toggle("pin"), .guide("close"), .openAdjust])
    }

    func testTheEmptyStateOffersPicturesAGLBAndMake() {
        let store = self.workspaceStore(version: false)
        let h = UIHarness(size: float2(1280, 800)) { Object3DWorkspace(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Drop a picture to model it, or a .glb to start from"))
        XCTAssertTrue(self.texts(h).contains("Import GLB…") && self.texts(h).contains("Add Picture…"))
        XCTAssertNotNil(store.frame("object3d-empty"))
        XCTAssertNotNil(store.frame("object3d-make-empty"))
        XCTAssertNil(store.frame("object3d-adjust"), "no tools without a version")
    }

    func testTheRetopologyBarShowsTheCagesTools() {
        let store = self.workspaceStore()
        let ws = store.workspace
        ws.retopoMode = true
        ws.retopoState = "editing"
        ws.retopoTool = "relax"
        ws.retopoStatus = "48 quads · 6 poles · 2 selected"
        ws.retopoSelected = 2
        ws.retopoCanUndo = true
        let h = UIHarness(size: float2(1280, 800)) { Object3DWorkspace(store: store) }
        h.settle()
        for title in ["48 quads · 6 poles · 2 selected", "Vertices", "Relax", "Merge", "Delete", "Undo", "Save Version", "X-ray"] {
            XCTAssertTrue(self.texts(h).contains(title), title)
        }
        XCTAssertNotNil(store.frame("object3d-retopo-bar"))
        XCTAssertNotNil(store.frame("object3d-retopo-tool"))
    }

    func testThePanelLooksAsRecorded() {
        self.looksAsRecorded("objects3d-panel", size: float2(270, 220)) { Objects3DPanel(store: self.panelStore()) }
    }

    func testTheWorkspaceLooksAsRecorded() {
        let store = self.workspaceStore()
        self.looksAsRecorded("object3d-workspace", size: float2(1280, 800)) { Object3DWorkspace(store: store) }
    }

    func testTheEmptyWorkspaceLooksAsRecorded() {
        let store = self.workspaceStore(version: false)
        self.looksAsRecorded("object3d-workspace-empty", size: float2(1280, 800)) { Object3DWorkspace(store: store) }
    }

    func testTheRetopologyBarLooksAsRecorded() {
        let store = self.workspaceStore()
        let ws = store.workspace
        ws.retopoMode = true
        ws.retopoState = "editing"
        ws.retopoTool = "strokes"
        ws.retopoStroke = "contour"
        ws.retopoStatus = "48 quads · 6 poles · 0 selected"
        self.looksAsRecorded("object3d-retopo-bar", size: float2(1280, 800)) { Object3DWorkspace(store: store) }
    }

    func testTheFormsLookAsRecorded() {
        let store = self.workspaceStore()
        let ws = store.workspace
        ws.adjustSize = "41"
        ws.adjustFaces = "1224"
        ws.adjustFacesHint = "fewer than 1,224"
        ws.adjustSummary = "Nothing changed yet."
        self.looksAsRecorded("object3d-adjust-form", size: float2(320, 380)) { Object3DAdjustForm(store: store) }
        ws.quadsGuides = "No guide loops"
        ws.quadsStamps = "0 detail stamps"
        self.looksAsRecorded("object3d-quads-form", size: float2(340, 640)) { Object3DQuadsForm(store: store) }
    }
}
