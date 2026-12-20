import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The sidebar's Node Library, headless: the node types by category, and what a click and a drag do.
@MainActor
final class NodeLibraryPanelTests: XCTestCase {
    private func store() -> NodeLibraryStore {
        let store = NodeLibraryStore(model: NodeLibraryModel())
        func node(_ type: String, _ name: String, _ category: String) -> NodeLibraryItem {
            let n = NodeLibraryItem(id: type)
            n.displayName = name
            n.category = category
            return n
        }
        store.setItems([
            node("LoadModel", "Load Model", "loaders"), node("TextEncode", "Text Encode", "conditioning"),
            node("EmptyLatent", "Empty Latent", "latent"), node("Sampler", "Sampler", "sampling"),
            node("VAEDecode", "VAE Decode", "latent"), node("SaveImage", "Save Image", "image"),
        ])
        return store
    }

    private func texts(_ h: UIHarness) -> [String] { h.all(Text.self).filter(\.mounted).map(\.text) }
    private func row(_ h: UIHarness, _ name: String) -> DraggableElement? {
        h.all(DraggableElement.self).first { $0.mounted && $0.nearestAncestor(NodeLibraryRow.self)?.item.displayName == name }
    }

    func testItListsTheNodesByCategory() {
        let store = self.store()
        let h = UIHarness(size: float2(270, 500)) { NodeLibraryPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Node Library", "Conditioning", "Image", "Latent", "Loaders", "Sampling", "Text Encode", "VAE Decode"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(store.rows.map(\.id), ["h:conditioning", "TextEncode", "h:image", "SaveImage", "h:latent", "EmptyLatent",
                                              "VAEDecode", "h:loaders", "LoadModel", "h:sampling", "Sampler"])
        // Nothing matches: it says so.
        store.setItems([])
        store.model.noMatches = true
        h.settle()
        XCTAssertTrue(self.texts(h).contains("No nodes match."))
    }

    func testAClickAddsAndADragCarriesTheNode() {
        let store = self.store()
        let done = expectation(description: "add")
        var asked: [NodeLibraryAction] = []
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(270, 500)) { NodeLibraryPanel(store: store) }
        h.settle()
        // A drag first: it carries the node out of the panel, and adds nothing on its own.
        let sampler = self.row(h, "Sampler")!
        let start = sampler.hitPosition + sampler.hitSize * 0.5
        h.mouseDown(at: start)
        h.mouseDrag(to: start + float2(20, 0))
        XCTAssertEqual(h.context.dragExport.items, [.text("aistudio-node:Sampler")])
        h.exportDrag(at: float2(-40, start.y))
        // A click adds on its release.
        let encode = self.row(h, "Text Encode")!
        h.click(at: encode.hitPosition + encode.hitSize * 0.5)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.add("TextEncode")])
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(270, 420)) { NodeLibraryPanel(store: self.store()) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "node-library-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "node-library-dark", testCase: self)
    }
}
