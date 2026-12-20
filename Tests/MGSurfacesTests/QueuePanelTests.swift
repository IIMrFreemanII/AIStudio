import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The sidebar's Queue panel, headless: what it shows from `QueueModel` and the rows' items, what the rows do as
/// their jobs change, and what its buttons and drags ask the app to do.
@MainActor
final class QueuePanelTests: XCTestCase {
    private func store() -> QueueStore {
        let model = QueueModel()
        model.isEmpty = false
        model.hasFinished = true
        model.hasPending = true
        let store = QueueStore(model: model)

        func job(_ id: String, _ title: String, _ state: String, _ detail: String, subtitle: String = "") -> QueueRowItem {
            let item = QueueRowItem(id: id)
            item.title = title
            item.state = state
            item.detail = detail
            item.subtitle = subtitle
            return item
        }
        let done = job("fox", "A red fox standing in fresh snow at sunrise", "done", "52.6s · seed 1", subtitle: "Fox at Sunrise")
        let running = job("shop", "A cozy coffee shop storefront", "running", "Step 3 of 8", subtitle: "Fox at Sunrise · on Studio Mac")
        running.showsProgress = true
        running.progress = 3.0 / 8
        let failed = job("dusk", "Dusk over the bay", "failed", "Out of memory: try a smaller size")
        let waiting = job("lighthouse", "A lighthouse at dusk, long exposure", "pending", "Waiting · seed 42", subtitle: "Untitled 2")
        let plot = job("plot-1", "XY plot · steps × cfg", "pending", "4 of 9 images")
        plot.isPlot = true
        plot.showsProgress = true
        plot.progress = 4.0 / 9
        store.setRows([done, running, failed, waiting, plot])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    /// The row button of the row titled `title`: the icon button in its row.
    private func rowButton(_ h: UIHarness, _ title: String) -> Button? {
        guard let row = self.allTexts(h).first(where: { $0.text == title })?.nearestAncestor(QueueRowView.self) else {
            return nil
        }
        return h.all(Button.self).first { $0.mounted && $0.nearestAncestor(QueueRowView.self) === row }
    }
    private func help(_ button: Button?) -> String? { button?.nearestAncestor(HelpElement.self)?.text }

    private func asked(_ store: QueueStore, _ count: Int) -> (XCTestExpectation, () -> [QueueAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [QueueAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testItShowsTheQueue() {
        let h = UIHarness(size: float2(300, 600)) { QueuePanel(store: self.store()) }
        let shown = self.texts(h)
        for text in ["Queue", "Clear Finished", "Cancel All", "A red fox standing in fresh snow at sunrise", "52.6s · seed 1",
                     "Fox at Sunrise · on Studio Mac", "Step 3 of 8", "Out of memory: try a smaller size",
                     "Waiting · seed 42", "XY plot · steps × cfg", "4 of 9 images"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains { $0.hasPrefix("Nothing queued") })
        XCTAssertEqual(h.all(ProgressView.self).filter(\.mounted).count, 2, "the running job and the plot")
        XCTAssertEqual(self.help(self.rowButton(h, "A cozy coffee shop storefront")), "Cancel")
        XCTAssertEqual(self.help(self.rowButton(h, "A red fox standing in fresh snow at sunrise")), "Remove")
        XCTAssertEqual(self.help(self.rowButton(h, "XY plot · steps × cfg")),
                       "Stop the plot (finished cells are still saved as a grid)")
    }

    func testRowsFollowTheQueue() {
        let store = self.store()
        let h = UIHarness(size: float2(300, 600)) { QueuePanel(store: store) }
        let running = store.item("shop")!
        running.state = "done"
        running.showsProgress = false
        running.detail = "41.0s · seed 7"
        store.model.hasPending = false
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains("41.0s · seed 7"))
        XCTAssertEqual(self.help(self.rowButton(h, "A cozy coffee shop storefront")), "Remove", "finished: Remove")
        XCTAssertNil(self.button(h, "Cancel All"), "nothing waits")

        // Emptied, the panel says how to queue.
        store.setRows([])
        store.model.isEmpty = true
        store.model.hasFinished = false
        XCTAssertNotNil(h.settle())
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Nothing queued") })
        XCTAssertNil(self.button(h, "Clear Finished"))
    }

    func testButtonsAndDragsAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 5)
        let h = UIHarness(size: float2(300, 600)) { QueuePanel(store: store) }
        self.button(h, "Clear Finished")?.action?()
        self.button(h, "Cancel All")?.action?()
        self.rowButton(h, "A cozy coffee shop storefront")?.action?()
        self.rowButton(h, "XY plot · steps × cfg")?.action?()
        // A drag reports SwiftUI's move arguments.
        h.first(ReorderElement.self)?.action?(IndexSet(integer: 3), 1)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.clearFinished, .cancelAll, .rowButton("shop"), .rowButton("plot-1"),
                                   .move(IndexSet(integer: 3), 1)])
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        let h = UIHarness(size: float2(300, 520)) { QueuePanel(store: store) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        // The running job's spinner turns: hold the clock still for the picture.
        XCTAssertNotNil(h.settle())
        assertSnapshot(h.snapshot(), named: "queue-panel-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "queue-panel-dark", testCase: self)
    }
}
