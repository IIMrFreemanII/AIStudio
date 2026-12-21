import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import XCTest

/// The UI-control pill, headless: its line from the model, Stop asking main, and how it looks.
@MainActor
final class UIControlPillTests: XCTestCase {
    private func store() -> UIControlPillStore {
        let store = UIControlPillStore(model: UIControlPillModel())
        store.model.shown = true
        store.model.line = "AIStudio is controlling Safari"
        return store
    }

    func testItSaysWhatTheAgentControlsAndStops() {
        let store = self.store()
        let h = UIHarness(size: float2(360, 40)) { UIControlPillView(store: store) }
        h.settle()
        XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == "AIStudio is controlling Safari" })
        store.model.line = "AIStudio is recording Notes"
        h.settle()
        XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == "AIStudio is recording Notes" }, "the line follows the model")
        let stopped = expectation(description: "stop")
        store.setStop { stopped.fulfill() }
        h.all(Text.self).first { $0.mounted && $0.text == "Stop" }?.nearestAncestor(Button.self)?.action?()
        wait(for: [stopped], timeout: 2)
    }

    func testItIdlesWhileShown() {
        let h = UIHarness(size: float2(360, 40)) { UIControlPillView(store: self.store()) }
        h.settle()
        let renders = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, renders, "a still pill draws nothing more")
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(360, 40)) { UIControlPillView(store: self.store()) }
        h.context.setTheme(.light)
        h.settle()
        assertSnapshot(h.snapshot(), named: "ui-control-pill-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "ui-control-pill-dark", testCase: self)
        h.context.setTheme(.light)
    }
}
