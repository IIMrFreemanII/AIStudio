import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The Models window, headless: what it shows from `ModelsModel` and the lists' items, what its rows do as their items
/// change, what its buttons and menus ask the app to do, and its sheets.
@MainActor
final class ModelsPanelTests: XCTestCase {
    private func store() -> ModelsStore {
        let model = ModelsModel()
        model.modelsDirectory = "/Users/me/AIStudio/models"
        model.loraFolder = "/Users/me/AIStudio/models/loras"
        let store = ModelsStore(model: model)

        let qwen = ModelsCatalogItem(id: "qwen")
        qwen.name = "Qwen-Image 2.1 Turbo"
        qwen.notes = "Text to image, 8 steps."
        qwen.isImage = true
        qwen.state = "installed"
        qwen.details = "Installed · about 20.5 GB ·"
        qwen.license = "Apache 2.0"
        let flux = ModelsCatalogItem(id: "flux")
        flux.name = "FLUX.1 dev"
        flux.notes = "Text to image."
        flux.gated = true
        flux.isImage = true
        flux.state = "downloading"
        flux.progress = 0.4
        flux.progressText = "9.2 of 23.0 GB · flux1-dev.safetensors"
        flux.details = "about 23.0 GB ·"
        flux.license = "FLUX.1 [dev] Non-Commercial"
        let wan = ModelsCatalogItem(id: "wan")
        wan.name = "Wan 2.2"
        wan.kind = "video"
        wan.notes = "Text to video."
        wan.details = "about 28.0 GB ·"
        wan.license = "Apache 2.0"
        let later = ModelsCatalogItem(id: "later")
        later.name = "Stable Audio"
        later.kind = "sound"
        later.supported = false
        later.details = "about 3.0 GB ·"
        later.license = "Community"
        store.setCatalog([qwen, flux, wan, later])

        let lora = ModelsLibraryItem(id: "grain")
        lora.title = "Film Grain"
        lora.family = "FLUX.1"
        lora.size = "171 MB"
        lora.places = "Mac ✓  ·  Studio —"
        lora.triggerWords = "grainy film"
        lora.menu = [LibraryMenuEntry("Rename…", "rename"), LibraryMenuEntry("FLUX.1", "family:flux.1", checked: true, kind: .family),
                     .separator, LibraryMenuEntry("Install on Studio", "installOn:studio"),
                     LibraryMenuEntry("Remove from Library", "remove", destructive: true)]
        store.setLibrary(.loras, [lora])

        let folder = ModelsFolderItem(path: "/Volumes/Models/my-flux")
        folder.name = "my-flux"
        folder.detail = "FluxPipeline"
        folder.usable = true
        store.setFolders([folder])
        return store
    }

    /// The tree's texts and the overlays' (sheets, dialogs, menus), mounted.
    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    /// The mounted button titled `title`: the button around its title's text, the topmost first.
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }

    private func asked(_ store: ModelsStore, _ count: Int) -> (XCTestExpectation, () -> [ModelsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [ModelsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        }, library: { _, _ in })
        return (done, { actions })
    }

    func testItShowsTheWindow() {
        let store = self.store()
        let h = UIHarness(size: float2(680, 2200)) { ModelsPanel(store: store) }
        let shown = self.texts(h)
        for text in ["Available Models", "Models from Links", "LoRAs", "Model Folders Added by Hand", "Hugging Face Token",
                     "Civitai API Key", "Qwen-Image 2.1 Turbo", "FLUX.1 dev", "Gated", "9.2 of 23.0 GB · flux1-dev.safetensors",
                     "Coming later", "Film Grain", "Mac ✓  ·  Studio —", "Trigger: grainy film", "my-flux", "FluxPipeline"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(shown.contains { $0.hasPrefix("Add a FLUX.1 dev fine-tune") }, "an empty list says what goes in it")
        XCTAssertTrue(shown.contains { $0.contains("/Users/me/AIStudio/models/loras") }, "where the LoRAs are kept")
        XCTAssertNotNil(self.button(h, "Use"), "an installed image model can be used")
        XCTAssertNotNil(self.button(h, "Delete…"))
        XCTAssertNotNil(self.button(h, "Stop"), "a download can stop")
        XCTAssertNotNil(self.button(h, "Download…"), "one not installed can download")
        XCTAssertNotNil(self.button(h, "Use for Images"))
        XCTAssertEqual(h.all(ProgressView.self).filter(\.mounted).count, 1)
        XCTAssertNil(self.button(h, "Remove Token"), "no token is saved")
    }

    func testRowsFollowTheirItems() {
        let store = self.store()
        let h = UIHarness(size: float2(680, 2200)) { ModelsPanel(store: store) }
        let flux = store.catalogItem("flux")!
        flux.state = "installed"
        flux.details = "Installed · about 23.0 GB ·"
        let wan = store.catalogItem("wan")!
        wan.resumable = true
        XCTAssertNotNil(h.settle())
        XCTAssertNil(self.button(h, "Stop"), "the download finished")
        XCTAssertEqual(h.all(Text.self).filter { $0.mounted && $0.text == "Use" }.count, 2)
        XCTAssertNotNil(self.button(h, "Resume…"), "unfinished files resume")
        XCTAssertNil(self.button(h, "Download…"))

        // A new item in a list makes its row; the empty text goes.
        let tune = ModelsLibraryItem(id: "tune")
        tune.title = "Pony Tune"
        store.setLibrary(.linkModels, [tune])
        store.model.hfTokenSaved = true
        XCTAssertNotNil(h.settle())
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("Pony Tune"))
        XCTAssertFalse(shown.contains { $0.hasPrefix("Add a FLUX.1 dev fine-tune") })
        XCTAssertNotNil(self.button(h, "Remove Token"))
    }

    func testButtonsAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 5)
        let h = UIHarness(size: float2(680, 2200)) { ModelsPanel(store: store) }
        self.button(h, "Download…")?.action?()
        self.button(h, "Stop")?.action?()
        self.button(h, "Add LoRA File…")?.action?()
        self.button(h, "Use for Images")?.action?()
        self.button(h, "Add Model from Link…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.download("wan"), .stop("flux"), .addFile, .useFolder("/Volumes/Models/my-flux"),
                                   .addFromLink("model")])
    }

    func testTheLibraryMenu() throws {
        let store = self.store()
        let chosen = expectation(description: "library")
        var got: (String, String)?
        store.setActions(perform: { _ in }, library: { id, action in
            got = (id, action)
            chosen.fulfill()
        })
        let h = UIHarness(size: float2(680, 2200)) { ModelsPanel(store: store) }
        let menu = try XCTUnwrap(h.all(Menu.self).first { $0.mounted }, "the row has its Actions menu")
        menu.open()
        XCTAssertNotNil(h.settle())
        XCTAssertNotNil(h.overlayAll(Submenu.self).first { $0.title == "Family" }, "families in a submenu")
        let install = try XCTUnwrap(self.allTexts(h).first { $0.text == "Install on Studio" }?.nearestAncestor(MenuItem.self))
        install.action?()
        wait(for: [chosen], timeout: 2)
        XCTAssertEqual(got?.0, "grain")
        XCTAssertEqual(got?.1, "installOn:studio")
    }

    func testTheDownloadSheet() {
        let store = self.store()
        let (done, actions) = self.asked(store, 1)
        let h = UIHarness(size: float2(680, 900)) { ModelsPanel(store: store) }
        let m = store.model
        m.downloadTitle = "Download Wan 2.2?"
        m.downloadID = "wan"
        m.downloadState = "checking"
        m.downloadShown = true
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("Checking the file list…"))

        m.downloadState = "ready"
        m.downloadFiles = "Files: 12 from huggingface.co/Wan-AI/Wan2.2"
        m.downloadSize = "28.10 GB"
        m.downloadFree = "400.0 GB"
        m.downloadLicenses = "Apache 2.0"
        XCTAssertNotNil(h.settle())
        let shown = self.texts(h)
        for text in ["Download Wan 2.2?", "Files: 12 from huggingface.co/Wan-AI/Wan2.2", "28.10 GB", "400.0 GB", "Apache 2.0"] {
            XCTAssertTrue(shown.contains(text), "the sheet shows \(text)")
        }
        XCTAssertTrue(self.button(h, "Download")?.isDisabled ?? false, "not before the license is accepted")
        let accept = h.overlayAll(Toggle.self).first { $0.mounted }
        accept?.onIsOnChange?(true)
        XCTAssertTrue(m.downloadAccepted)
        XCTAssertNotNil(h.settle())
        XCTAssertFalse(self.button(h, "Download")?.isDisabled ?? true)
        self.button(h, "Download")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.startDownload])

        // Cancel closes it.
        self.button(h, "Cancel")?.action?()
        XCTAssertFalse(m.downloadShown)
    }

    func testTheTrashDialogAndTheRenameSheet() {
        let store = self.store()
        let (done, actions) = self.asked(store, 2)
        let h = UIHarness(size: float2(680, 900)) { ModelsPanel(store: store) }
        let m = store.model
        m.trashTitle = "Move Qwen-Image 2.1 Turbo to the Trash?"
        m.trashMessage = "It goes to the Trash."
        m.trashShown = true
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("Move Qwen-Image 2.1 Turbo to the Trash?"))
        self.button(h, "Move to Trash")?.action?()
        XCTAssertNotNil(h.settle())

        m.renameDraft = "Grain"
        m.renameShown = true
        XCTAssertNotNil(h.settle())
        let field = h.overlayAll(TextField.self).first { $0.mounted && $0.text == "Grain" }
        XCTAssertNotNil(field, "the field holds the title")
        field?.onTextChange?("Fine Grain")
        XCTAssertEqual(m.renameDraft, "Fine Grain")
        self.button(h, "Rename")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.confirmTrash, .rename])
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        let h = UIHarness(size: float2(680, 900)) { ModelsPanel(store: store) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        XCTAssertNotNil(h.settle())
        assertSnapshot(h.snapshot(), named: "models-window-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "models-window-dark", testCase: self)
    }
}
