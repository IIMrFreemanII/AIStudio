import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The sidebar's Assets panel, headless: both tabs from `AssetsModel` and the files' items, the grid's columns,
/// what its buttons, clicks, menus and drops ask the app to do, and that a file drags out as its URL.
@MainActor
final class AssetsPanelTests: XCTestCase {
    private static let folder = "/Users/me/AIStudio/input"

    /// A square of one colour: a thumbnail.
    private static func swatch(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        NSColor.white.setFill()
        NSRect(x: 8, y: 8, width: 24, height: 24).fill()
        image.unlockFocus()
        return image
    }

    private func store(tab: String = "input") -> AssetsStore {
        let model = AssetsModel()
        model.tab = tab
        model.inputEmpty = false
        model.outputEmpty = false
        model.inputFolder = Self.folder
        let store = AssetsStore(model: model)
        func cell(_ id: String, _ kind: String, _ title: String, thumbnail: NSColor? = nil) -> AssetCell {
            let c = AssetCell(id: id)
            c.kind = kind
            c.title = title
            c.loadTitle = "Add to Workflow as Load " + (kind == "mask" ? "Mask" : "Image")
            if let thumbnail {
                c.thumbnail = Self.swatch(thumbnail)
                c.hasThumbnail = true
            }
            return c
        }
        let fox = cell(Self.folder + "/fox.png", "image", "fox.png", thumbnail: .systemOrange)
        fox.canReference = true
        let mask = cell(Self.folder + "/masks/mask-1.png", "mask", "masks/mask-1.png", thumbnail: .black)
        let clip = cell(Self.folder + "/clip.mp4", "video", "clip.mp4", thumbnail: .systemBlue)
        let tone = cell(Self.folder + "/tone.wav", "audio", "tone.wav")
        tone.peaks = (0..<24).map { Float(abs(sin(Double($0) / 3))) }
        let cube = cell(Self.folder + "/cube.glb", "model3d", "cube.glb")
        let input = [fox, mask, clip, tone, cube]
        store.setCells(.input, all: input, shown: input.map(\.id))

        let out = "/Users/me/Pictures/AIStudio/Fox at Sunrise/"
        let r1 = cell(out + "image_00002.png", "image", "A red fox standing in fresh snow at sunrise", thumbnail: .systemRed)
        r1.detail = "Fox at Sunrise · 2 hours ago"
        r1.favorite = true
        r1.selected = true
        let r2 = cell(out + "image_00001.png", "image", "A lighthouse at dusk, long exposure", thumbnail: .systemTeal)
        r2.detail = "Fox at Sunrise · yesterday"
        r2.compared = true
        r2.canCompare = true
        let r3 = cell(out + "sound_00001.wav", "audio", "Rain on a tin roof")
        r3.detail = "Sound · last week"
        r3.peaks = tone.peaks
        let output = [r1, r2, r3]
        store.setCells(.output, all: output, shown: output.map(\.id))
        store.setWorkflows(["Fox at Sunrise", "Sound"])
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
    private func cells(_ h: UIHarness) -> [AssetThumbCell] { h.all(AssetThumbCell.self).filter(\.mounted) }

    private func asked(_ store: AssetsStore, _ count: Int) -> (XCTestExpectation, () -> [AssetsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [AssetsAction] = []
        store.setActions(perform: { action in
            // Cells ask for their thumbnails as they come into view: not what these tests click.
            if case .thumbnail = action { return }
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testInputShowsTheFilesInAGrid() {
        let store = self.store()
        let h = UIHarness(size: float2(270, 600)) { AssetsPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Assets", "Input", "Output", "fox.png", "masks/mask-1.png", "clip.mp4", "tone.wav", "cube.glb"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        for help in ["Import files into the input folder", "Open the input folder in Finder", "Refresh the input folder"] {
            XCTAssertNotNil(self.iconButton(h, help), help)
        }
        XCTAssertEqual(store.columnCount(.input), 2, "two cells fit the 270-point panel")
        XCTAssertEqual(store.rows(.input).count, 3)
        XCTAssertEqual(self.cells(h).count, 5)
        XCTAssertFalse(shown.contains { $0.hasPrefix("Drop images") })

        // Wider, a third column.
        let wide = self.store()
        let w = UIHarness(size: float2(400, 600)) { AssetsPanel(store: wide) }
        w.settle()
        XCTAssertEqual(wide.columnCount(.input), 3)
        XCTAssertEqual(wide.rows(.input).count, 2)

        // Empty, it says how to add files.
        store.setCells(.input, all: [], shown: [])
        store.model.inputEmpty = true
        h.settle()
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Drop images, videos or sounds here") && $0.contains(Self.folder) })
    }

    func testOutputListsTheResultsOrShowsAGrid() {
        let store = self.store(tab: "output")
        let h = UIHarness(size: float2(270, 600)) { AssetsPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["A red fox standing in fresh snow at sunrise", "Fox at Sunrise · 2 hours ago", "★", "B",
                     "Favorites", "Grid", "All workflows"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(OutputRow.self).filter(\.mounted).count, 3)
        XCTAssertNotNil(self.iconButton(h, "Open the output folder in Finder"))

        store.model.gridLayout = true
        h.settle()
        XCTAssertEqual(h.all(OutputRow.self).filter(\.mounted).count, 0)
        XCTAssertEqual(self.cells(h).count, 3, "the grid's cells")
        XCTAssertEqual(store.columnCount(.output), 3)

        // Nothing matches the filters.
        store.setCells(.output, all: store.allItems(.output), shown: [])
        store.model.outputNoMatch = true
        store.model.favoritesOnly = true
        h.settle()
        XCTAssertTrue(self.texts(h).contains("No favorites match."))
    }

    func testButtonsClicksAndMenusAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 9)
        let h = UIHarness(size: float2(270, 600)) { AssetsPanel(store: store) }
        h.settle()
        self.iconButton(h, "Import files into the input folder")?.action?()
        self.iconButton(h, "Refresh the input folder")?.action?()
        let fox = self.cells(h).first { $0.item.title == "fox.png" }!
        let click = Input()
        click.clickCount = 2
        fox.tapped(click)
        let menu = AssetThumbCell.inputMenu(store, fox.item).compactMap { $0 as? MenuItem }
        XCTAssertEqual(menu.count, 5, "add, reference, rename, reveal, trash")
        menu.first?.action?()
        menu[1].action?()
        let mask = self.cells(h).first { $0.item.kind == "mask" }!
        XCTAssertEqual(AssetThumbCell.inputMenu(store, mask.item).compactMap { $0 as? MenuItem }.count, 4,
                       "a mask is no reference image")
        let results = store.allItems(.output)
        let resultMenu = AssetThumbCell.outputMenu(store, results[1]).compactMap { $0 as? MenuItem }
        XCTAssertEqual(resultMenu.count, 8)
        XCTAssertFalse(AssetThumbCell.outputMenu(store, results[0]).compactMap { $0 as? MenuItem }[2].isEnabled,
                       "the shown image is not compared with itself")
        resultMenu[2].action?()
        resultMenu[5].action?()
        // A drop from Finder on the grid imports the files.
        let scroll = h.first(DropDestinationBase.self)!
        h.dropExternal([.file(URL(fileURLWithPath: "/tmp/new.png"))], at: scroll.position + float2(40, 200))
        // Its workflow menu.
        let panel = h.first(AssetsPanel.self)!
        store.model.tab = "output"
        h.settle()
        (panel.workflowEntries().compactMap { $0 as? MenuItem }.last)?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [
            .importFiles, .refreshInput, .showInput(Self.folder + "/fox.png", viewer: true),
            .addToWorkflow(Self.folder + "/fox.png"), .useAsReference(Self.folder + "/fox.png"),
            .showOutput(results[1].id, viewer: false, compare: true), .toggleFavorite(results[1].id),
            .importURLs([URL(fileURLWithPath: "/tmp/new.png")]), .setWorkflow("Sound"),
        ])
    }

    func testAFileDragsOutAsItsURL() {
        let store = self.store()
        let h = UIHarness(size: float2(270, 600)) { AssetsPanel(store: store) }
        h.settle()
        let cell = self.cells(h).first { $0.item.title == "fox.png" }!
        let fox = h.all(DraggableElement.self).first { $0.mounted && $0.nearestAncestor(AssetThumbCell.self) === cell }!
        let start = fox.hitPosition + fox.hitSize * 0.5
        h.mouseDown(at: start)
        h.mouseDrag(to: start + float2(20, 0))
        XCTAssertEqual(h.context.dragExport.items, [.file(URL(fileURLWithPath: Self.folder + "/fox.png"))],
                       "out of the panel, the graph editor gets the file")
        XCTAssertEqual(h.exportDrag(at: float2(-40, start.y)).count, 1)
        XCTAssertFalse(h.context.isDragging)
    }

    func testTheRenameSheetNeedsAName() {
        let store = self.store()
        store.model.renameShown = true
        store.model.renameTitle = "Rename “fox”"
        store.model.renameDraft = ""
        let h = UIHarness(size: float2(360, 160)) { AssetRenameSheet(store: store) }
        XCTAssertTrue(self.texts(h).contains("Rename “fox”"))
        XCTAssertTrue(self.button(h, "Rename")?.isDisabled ?? false)
        store.model.renameDraft = "fox in snow"
        h.settle()
        XCTAssertFalse(self.button(h, "Rename")?.isDisabled ?? true)
        let (done, actions) = self.asked(store, 1)
        self.button(h, "Rename")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.confirmRename])
        self.button(h, "Cancel")?.action?()
        XCTAssertFalse(store.model.renameShown)
    }

    func testItLooksAsRecorded() {
        let input = UIHarness(size: float2(270, 560)) { AssetsPanel(store: self.store()) }
        let output = UIHarness(size: float2(270, 560)) { AssetsPanel(store: self.store(tab: "output")) }
        let gridStore = self.store(tab: "output")
        gridStore.model.gridLayout = true
        let grid = UIHarness(size: float2(270, 360)) { AssetsPanel(store: gridStore) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        input.context.setTheme(.light)
        defer { input.context.setTheme(.light) }
        for (h, name) in [(input, "assets-input"), (output, "assets-output"), (grid, "assets-output-grid")] {
            h.context.setTheme(.light)
            h.settle()
            assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
            h.context.setTheme(.dark)
            h.settle()
            assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
        }
    }
}
