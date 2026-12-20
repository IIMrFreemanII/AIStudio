import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The sidebar's Servers panel, headless: what it shows from `ServersModel` and the rows' items, what its rows do as
/// their servers answer, what its buttons, clicks and menus ask the app to do, and the editor sheet.
@MainActor
final class ServersPanelTests: XCTestCase {
    private func store(gpu: Bool = true) -> ServersStore {
        let model = ServersModel()
        model.hasMacServers = true
        model.hasGPUServers = gpu
        let store = ServersStore(model: model)

        let local = ServerItem(id: "local")
        local.name = "This Mac"
        local.detail = "Runs here with MLX"
        local.status = "none"
        let studio = ServerItem(id: "studio")
        studio.name = "Studio Mac"
        studio.detail = "https://studio.tail1234.ts.net"
        studio.status = "online"
        studio.isTarget = true
        studio.info = "Apple M2 Ultra · 192 GB · 4 models"
        studio.hasDashboard = true
        let rented = ServerItem(id: "rented")
        rented.name = "Rented Mac"
        rented.detail = "http://203.0.113.7:8188"
        rented.status = "offline"
        rented.failure = "Connection refused: is the server running, and on this address?"
        rented.insecure = true
        rented.hasDashboard = true
        store.setServers(.mac, [local, studio, rented])

        if gpu {
            let modal = ServerItem(id: "modal")
            modal.name = "Modal"
            modal.detail = "https://you--aistudio-gpu-api.modal.run"
            modal.gpu = true
            modal.status = "online"
            modal.gpuSummary = "4 functions · L40S–H100 · from $1.95/h"
            modal.gpuTasks = "Wan 2.2 Text to Video · H100 · $3.95/h\nFLUX.1 dev · L40S · $1.95/h · not downloaded yet"
            modal.gpuRunner = "Modal: billed per second, idle after 120 s"
            store.setServers(.gpu, [modal])
        }
        return store
    }

    /// The tree's texts and the overlays' (sheets, menus), mounted.
    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    /// The mounted icon button whose tooltip is `help`.
    private func iconButton(_ h: UIHarness, _ help: String) -> Button? {
        h.all(Button.self).first { $0.mounted && $0.nearestAncestor(HelpElement.self)?.text == help }
    }
    /// The row of the server named `name`: its context menu.
    private func rowMenu(_ h: UIHarness, _ name: String) -> ContextMenuElement? {
        self.allTexts(h).first { $0.text == name }?.nearestAncestor(ContextMenuElement.self)
    }
    private func menuItem(_ h: UIHarness, _ title: String) -> MenuItem? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(MenuItem.self)
    }

    private func asked(_ store: ServersStore, _ count: Int) -> (XCTestExpectation, () -> [ServersAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [ServersAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testItShowsThePanel() {
        let h = UIHarness(size: float2(300, 700)) { ServersPanel(store: self.store()) }
        let shown = self.texts(h)
        for text in ["Servers", "This Mac", "Runs here with MLX", "Studio Mac", "Apple M2 Ultra · 192 GB · 4 models",
                     "Rented Mac", "Connection refused: is the server running, and on this address?", "GPU Servers",
                     "Modal", "4 functions · L40S–H100 · from $1.95/h"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(shown.contains { $0.hasPrefix("Plain http to a public address") }, "the plain-http warning")
        XCTAssertFalse(shown.contains { $0.hasPrefix("Add a GPU server") }, "no empty text with a GPU server")
        XCTAssertFalse(shown.contains { $0.contains("not downloaded yet") }, "the functions start hidden")
        XCTAssertNotNil(self.iconButton(h, "Check every server"))
        XCTAssertNotNil(self.iconButton(h, "Add a server"))
    }

    func testRowsFollowTheirServers() {
        let store = self.store(gpu: false)
        let h = UIHarness(size: float2(300, 700)) { ServersPanel(store: store) }
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Add a GPU server") }, "an empty GPU list says what goes in it")

        let rented = store.item("rented")!
        rented.status = "online"
        rented.failure = ""
        rented.info = "Apple M4 Max · 128 GB · 2 models"
        store.model.refreshing = true
        XCTAssertNotNil(h.settle())
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("Apple M4 Max · 128 GB · 2 models"))
        XCTAssertFalse(shown.contains { $0.hasPrefix("Connection refused") })
        XCTAssertNotNil(self.iconButton(h, "Checking the servers…"), "the refresh says it is checking")
        XCTAssertTrue(self.iconButton(h, "Checking the servers…")?.isDisabled ?? false)

        // A server removed takes its row.
        store.setServers(.mac, [store.item("local")!, store.item("studio")!])
        XCTAssertNotNil(h.settle())
        XCTAssertFalse(self.texts(h).contains("Rented Mac"))
    }

    func testClicksAndMenusAskTheApp() throws {
        let store = self.store()
        let (done, actions) = self.asked(store, 5)
        let h = UIHarness(size: float2(300, 700)) { ServersPanel(store: store) }
        self.iconButton(h, "Check every server")?.action?()
        self.iconButton(h, "Add a server")?.action?()
        // A click on This Mac runs the tab there.
        let local = try XCTUnwrap(self.allTexts(h).first { $0.text == "This Mac" })
        h.click(on: try XCTUnwrap(local.nearestAncestor(HittableView.self)))
        // The offline Mac's menu: check it, then remove it.
        let menu = try XCTUnwrap(self.rowMenu(h, "Rented Mac"), "a server row has its menu")
        menu.open()
        XCTAssertNotNil(h.settle())
        for title in ["Run This Tab Here", "Check Connection", "Open Dashboard", "Edit…", "Remove"] {
            XCTAssertNotNil(self.menuItem(h, title), "the menu has \(title)")
        }
        self.menuItem(h, "Check Connection")?.action?()
        menu.open()
        XCTAssertNotNil(h.settle())
        self.menuItem(h, "Remove")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.refreshAll, .add, .target("local"), .check("rented"), .remove("rented")])
    }

    func testAGPUServersMenu() throws {
        let store = self.store()
        let (done, actions) = self.asked(store, 1)
        let h = UIHarness(size: float2(300, 700)) { ServersPanel(store: store) }
        let menu = try XCTUnwrap(self.rowMenu(h, "Modal"))
        menu.open()
        XCTAssertNotNil(h.settle())
        XCTAssertNil(self.menuItem(h, "Run This Tab Here"), "its nodes pick it: it is no run target")
        XCTAssertNil(self.menuItem(h, "Open Dashboard"))
        XCTAssertNotNil(self.menuItem(h, "Check Connection"))
        self.menuItem(h, "Edit…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.edit("modal")])
    }

    func testTheFunctionsDisclose() {
        let store = self.store()
        let h = UIHarness(size: float2(300, 700)) { ServersPanel(store: store) }
        self.button(h, "4 functions · L40S–H100 · from $1.95/h")?.action?()
        XCTAssertTrue(store.item("modal")!.tasksOpen)
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains { $0.contains("FLUX.1 dev · L40S · $1.95/h · not downloaded yet") })
        XCTAssertTrue(self.texts(h).contains("Modal: billed per second, idle after 120 s"))
    }

    func testTheEditor() {
        let store = self.store()
        let (done, actions) = self.asked(store, 2)
        let h = UIHarness(size: float2(560, 600)) { ServersPanel(store: store) }
        let m = store.model
        m.editorIsNew = true
        m.editorKind = "aistudio"
        m.editorURL = "http://"
        m.editorShown = true
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("Add Server"))
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Another Mac running") })
        XCTAssertTrue(self.button(h, "Test")?.isDisabled ?? false, "no test before the URL is one")
        XCTAssertTrue(self.button(h, "Save")?.isDisabled ?? false)

        // The kind picked, a URL and a token typed: the bridge works out the URL (here, by hand).
        h.overlayAll(Picker.self).first { $0.mounted }?.onSelectionChange?("gpu")
        XCTAssertEqual(m.editorKind, "gpu")
        let fields = h.overlayAll(TextField.self).filter(\.mounted)
        fields.first { $0.prompt.hasPrefix("https://") }?.onTextChange?("http://203.0.113.7:8000")
        XCTAssertEqual(m.editorURL, "http://203.0.113.7:8000")
        h.overlayAll(SecureField.self).first { $0.mounted }?.onTextChange?("secret")
        XCTAssertEqual(m.editorToken, "secret")
        m.editorURLValid = true
        m.editorInsecure = true
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Runs the Cloud GPU nodes") })
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("This is plain http to a public address") })
        XCTAssertFalse(self.button(h, "Save")?.isDisabled ?? true)
        self.button(h, "Test")?.action?()
        self.button(h, "Save")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.test, .save])

        // A saved server's editor: no kind to pick, Save without a new token.
        m.editorIsNew = false
        m.editorToken = ""
        m.editorResult = "Connection refused"
        m.editorOK = false
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("Edit Server"))
        XCTAssertNil(h.overlayAll(Picker.self).first { $0.mounted })
        XCTAssertTrue(self.texts(h).contains("Connection refused"))
        XCTAssertFalse(self.button(h, "Save")?.isDisabled ?? true)
        self.button(h, "Cancel")?.action?()
        XCTAssertFalse(m.editorShown)
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        let h = UIHarness(size: float2(300, 640)) { ServersPanel(store: store) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        XCTAssertNotNil(h.settle())
        assertSnapshot(h.snapshot(), named: "servers-panel-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "servers-panel-dark", testCase: self)

        h.context.setTheme(.light)
        let m = store.model
        m.editorIsNew = true
        m.editorKind = "gpu"
        m.editorURL = "https://"
        m.editorShown = true
        XCTAssertNotNil(h.settle())
        let editor = UIHarness(size: float2(460, 420)) { ServerEditorSheet(store: store) }
        XCTAssertNotNil(editor.settle())
        assertSnapshot(editor.snapshot(), named: "server-editor-light", testCase: self)
        editor.context.setTheme(.dark)
        editor.settle()
        assertSnapshot(editor.snapshot(), named: "server-editor-dark", testCase: self)
    }
}
