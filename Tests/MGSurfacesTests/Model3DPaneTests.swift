import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The 3D viewer's pane, headless: its bar, its empty states, the viewport slot (a flat placeholder: no app made a
/// viewport, so the goldens don't depend on the GPU), and what the bar asks for.
@MainActor
final class Model3DPaneTests: XCTestCase {
    private func store(live: Bool = true) -> Viewer3DStore {
        let store = Viewer3DStore()
        let pane = store.pane("result")
        pane.live = live
        pane.hasGLB = true
        pane.hasUSDZ = true
        pane.canReveal = true
        pane.status = "12,480 faces · 6,300 vertices"
        pane.inspect = [.item("base_color", "Base Color"), .item("roughness", "Roughness")]
        pane.lighting = [.header("Environment"), .item("environment:studio", "Studio", checked: true),
                         .separator, .item("ground", "Ground shadow", checked: true)]
        return store
    }

    func testTheBarAsksTheAppAndTheSegmentsWriteTheMode() throws {
        let store = self.store()
        var asked: [Viewer3DAction] = []
        let done = expectation(description: "reveal")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(900, 420)) { Model3DPane(store: store, id: "result") }
        h.settle()
        for title in ["Export", "12,480 faces · 6,300 vertices", "Inspect", "Lighting", "Render"] {
            XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == title }, title)
        }
        // The segmented control's Clay segment writes the pane's mode (the bridge reads it back).
        let clay = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "Clay" })
        h.click(at: clay.position + clay.getSize() / 2)
        h.settle()
        XCTAssertEqual(store.pane("result").mode, "clay")
        // Export ▸ Show in Finder.
        let export = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "Export" }?.nearestAncestor(Menu.self))
        export.open()
        h.settle()
        let reveal = try XCTUnwrap(h.overlayAll(Text.self).first { $0.mounted && $0.text == "Show in Finder" }?.nearestAncestor(MenuItem.self))
        reveal.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.reveal("result")])
    }

    func testANoModelStateShowsWhyAndNoBar() {
        let store = Viewer3DStore()
        let pane = store.pane("viewer")
        pane.emptyTitle = "No model to show"
        pane.emptyMessage = "This model has no GLB or USDZ beside it."
        let h = UIHarness(size: float2(600, 360)) { Model3DPane(store: store, id: "viewer") }
        h.settle()
        XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == "No model to show" })
        XCTAssertFalse(h.all(Text.self).contains { $0.mounted && $0.text == "Lighting" }, "no bar without a file")
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(900, 420)) { Model3DPane(store: self.store(), id: "result") }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "model3d-pane-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "model3d-pane-dark", testCase: self)
    }
}
