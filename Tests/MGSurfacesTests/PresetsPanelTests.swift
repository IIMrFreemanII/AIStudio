import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The Presets panel, the gallery (⌘N) and the Save as Preset sheet, headless: what they show from `PresetsModel`
/// and the presets' items, and what their rows, cards and buttons ask the app to do.
@MainActor
final class PresetsPanelTests: XCTestCase {
    private func store() -> PresetsStore {
        let store = PresetsStore(model: PresetsModel())
        func preset(_ id: String, _ name: String, _ model: String, _ category: String, _ summary: String,
                    available: Bool = true, needsServer: Bool = false, builtIn: Bool = true) -> PresetItem {
            let item = PresetItem(id: id)
            item.name = name
            item.modelName = model
            item.category = category
            item.summary = summary
            item.available = available
            item.needsServer = needsServer
            item.missingLabel = needsServer ? "Add GPU Server…" : "Get Model…"
            item.isBuiltIn = builtIn
            return item
        }
        let items = [
            preset("t2i", "Text to Image", "Qwen-Image 2.1", "image", "Fast 8-step pictures; good at writing text into the image."),
            preset("edit", "Edit an Image", "Qwen-Image 2.1", "image", "Choose a picture and describe the change; the rest is kept."),
            preset("flux", "Flux Text to Image", "FLUX.1 [dev]", "image", "28 steps at guidance 3.5.", available: false),
            preset("flux-gpu", "FLUX.1 dev · Cloud GPU", "FLUX.1 [dev]", "image", "On an NVIDIA GPU, billed per second.",
                   available: false, needsServer: true),
            preset("mine", "My Foxes", "Custom", "image", "Foxes in the snow.", builtIn: false),
            preset("ltx", "Text to Video", "LTX-Video", "video", "Five seconds of video from a prompt."),
            preset("speech", "Speech", "Kokoro", "speech", "Read the prompt aloud."),
        ]
        let order = PresetCategoryStyle.order
        store.setPresets(items, categories: order)
        store.setGallery(items.map(\.id), categories: order)
        store.model.presetsFolder = "/Users/me/AIStudio/presets"
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    private func row(_ h: UIHarness, _ name: String) -> ListRow? {
        self.allTexts(h).first { $0.text == name }?.nearestAncestor(ListRow.self)
    }
    private func card(_ h: UIHarness, _ name: String) -> PresetCard? {
        self.allTexts(h).first { $0.text == name }?.nearestAncestor(PresetCard.self)
    }

    private func asked(_ store: PresetsStore, _ count: Int) -> (XCTestExpectation, () -> [PresetsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [PresetsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testThePanelShowsPresetsByCategory() {
        let h = UIHarness(size: float2(270, 600)) { PresetsPanel(store: self.store()) }
        let shown = self.texts(h)
        for text in ["Presets", "Gallery…", "Image", "Video", "Speech", "Text to Image", "Qwen-Image 2.1",
                     "Flux Text to Image", "Text to Video", "Save Current Workflow as Preset…"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("Music"), "no title for a category with no presets")
        XCTAssertEqual(shown.filter { $0 == "Get" }.count, 1, "the preset whose model is missing")
        XCTAssertEqual(shown.filter { $0 == "Add" }.count, 1, "the one that needs a GPU server")
        XCTAssertEqual(self.button(h, "Add")?.nearestAncestor(HelpElement.self)?.text, "Add a GPU server (Servers panel)")
    }

    func testThePanelAsksTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 4)
        let h = UIHarness(size: float2(270, 600)) { PresetsPanel(store: store) }
        self.row(h, "Text to Image")?.action?()
        self.button(h, "Get")?.action?()
        self.button(h, "Gallery…")?.action?()
        self.button(h, "Save Current Workflow as Preset…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.open("t2i"), .getModel("flux"), .showGallery, .showSave])
    }

    func testAPresetsMenu() {
        let store = self.store()
        let h = UIHarness(size: float2(270, 600)) { PresetsPanel(store: store) }
        func items(_ name: String) -> [MenuItem] {
            let row = self.allTexts(h).first { $0.text == name }!.nearestAncestor(PresetRow.self)!
            return row.menuEntries().compactMap { $0 as? MenuItem }
        }
        XCTAssertEqual(items("Text to Image").count, 1, "a built-in preset only opens")
        XCTAssertEqual(items("My Foxes").count, 2, "one of yours can be deleted too")
        XCTAssertFalse(items("Flux Text to Image")[0].isEnabled, "one that can't run doesn't open")
    }

    func testTheGalleryShowsCardsInRows() {
        let store = self.store()
        let h = UIHarness(size: float2(820, 640)) { PresetGallery(store: store) }
        let shown = self.texts(h)
        for text in ["New Workflow", "Image", "Video", "Speech", "Text to Image", "Edit an Image", "Get Model…",
                     "Add GPU Server…", "Blank Text to Image (⌘T)", "Open Workflow…", "Cancel"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        // Five image presets: a row of three and a row of two.
        XCTAssertEqual(store.galleryRows.map(\.id), ["h:image", "c:image:0", "c:image:1", "h:video", "c:video:0",
                                                     "h:speech", "c:speech:0"])
        XCTAssertEqual(store.cards("c:image:1").map(\.id), ["flux-gpu", "mine"])
        XCTAssertLessThanOrEqual(h.first(PresetGallery.self)!.getSize().x, 820, "the header fits the sheet")

        // A search with no match says so; the bridge empties the cards.
        store.setGallery([], categories: PresetCategoryStyle.order)
        store.model.noMatches = true
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("No presets match."))
        XCTAssertNil(self.card(h, "Text to Image"))
    }

    func testTheGalleryAsksTheApp() {
        let store = self.store()
        store.model.galleryShown = true
        let (done, actions) = self.asked(store, 4)
        let h = UIHarness(size: float2(820, 640)) { PresetGallery(store: store) }
        self.card(h, "Edit an Image")?.tapped()
        self.allTexts(h).first { $0.text == "Get Model…" }?.nearestAncestor(Button.self)?.action?()
        self.button(h, "Blank Text to Image (⌘T)")?.action?()
        self.button(h, "Open Workflow…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.open("edit"), .getModel("flux"), .blank, .openWorkflow])
        self.button(h, "Cancel")?.action?()
        XCTAssertFalse(store.model.galleryShown, "Cancel closes it")
    }

    func testTheSaveSheetNeedsAName() {
        let store = self.store()
        store.model.saveShown = true
        let h = UIHarness(size: float2(460, 400)) { SavePresetSheet(store: store) }
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Saved to /Users/me/AIStudio/presets.") })
        XCTAssertTrue(self.button(h, "Save Preset")?.isDisabled ?? false, "no preset without a name")
        store.model.saveName = "My Foxes"
        XCTAssertNotNil(h.settle())
        XCTAssertFalse(self.button(h, "Save Preset")?.isDisabled ?? true)
        let (done, actions) = self.asked(store, 1)
        self.button(h, "Save Preset")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.save])
        self.button(h, "Cancel")?.action?()
        XCTAssertFalse(store.model.saveShown)
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        let panel = UIHarness(size: float2(270, 560)) { PresetsPanel(store: store) }
        let gallery = UIHarness(size: float2(820, 640)) { PresetGallery(store: store) }
        store.model.saveName = "My Foxes"
        store.model.saveSummary = "Foxes in the snow"
        let sheet = UIHarness(size: float2(460, 330)) { SavePresetSheet(store: store) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        panel.context.setTheme(.light)
        defer { panel.context.setTheme(.light) }
        for (h, name) in [(panel, "presets-panel"), (gallery, "preset-gallery"), (sheet, "save-preset")] {
            h.context.setTheme(.light)
            h.settle()
            assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
            h.context.setTheme(.dark)
            h.settle()
            assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
        }
    }
}
