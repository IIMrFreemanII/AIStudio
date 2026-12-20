import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The main window's tree, headless: the rail asks for its panel, a handle's drag resizes its column, the layout
/// light and dark. Its panels are the app's shared stores, empty here.
@MainActor
final class MainWindowTests: XCTestCase {
    private func store() -> MainWindowStore {
        let store = MainWindowStore()
        store.model.panel = "workflows"
        store.model.title = "Untitled"
        store.model.memoryText = "6.2 of 48 GB"
        store.model.memoryFraction = 0.13
        store.setRail((["home"] + MainPanel.allCases.filter { $0 != .metalGraphics }.map(\.rawValue)).map { id in
            let item = RailItem(id: id)
            let panel = MainPanel(rawValue: id)
            item.title = panel?.title ?? "Welcome (⌘0)"
            item.image = RailItem.symbol(panel?.symbol ?? "house")
            item.selected = id == "workflows"
            item.badge = id == "queue" ? 2 : 0
            return item
        })
        return store
    }

    func testARailIconAsksForItsPanel() throws {
        let store = self.store()
        var asked: [MainWindowAction] = []
        let done = expectation(description: "rail")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(1200, 760)) { MainWindow(store: store) }
        h.settle()
        let item = try XCTUnwrap(store.railItem("assets"))
        XCTAssertGreaterThan(item.frame.z, 0)
        h.click(at: float2(item.frame.x, item.frame.y) + float2(item.frame.z, item.frame.w) * 0.5)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.rail("assets")])
    }

    func testDraggingAHandleResizesItsColumn() {
        let store = self.store()
        let h = UIHarness(size: float2(1200, 760)) { MainWindow(store: store) }
        h.settle()
        // The inspector's handle: just left of it, at the window's right edge less its width.
        let x = 1200 - store.model.inspectorWidth - 2.5
        h.drag(from: float2(x, 400), to: float2(x - 60, 400))
        h.settle()
        XCTAssertEqual(store.model.inspectorWidth, 390, accuracy: 1)
        let sidebarX = 44 + 1 + store.model.sidebarWidth + 2.5
        h.drag(from: float2(sidebarX, 400), to: float2(sidebarX + 500, 400))
        h.settle()
        XCTAssertEqual(store.model.sidebarWidth, 420, accuracy: 0.5, "clamped as the SwiftUI handle was")
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        // The results pane as the bridge leaves it with nothing to show: its title bar.
        ResultsStore.shared.model.collapsed = true
        defer { ResultsStore.shared.model.collapsed = false }
        let h = UIHarness(size: float2(1200, 760)) { MainWindow(store: store) }
        defer { h.context.setTheme(.light) }
        for theme in [("light", Theme.light), ("dark", Theme.dark)] {
            h.context.setTheme(theme.1)
            h.settle()
            assertSnapshot(h.snapshot(), named: "main-window-\(theme.0)", testCase: self)
        }
    }
}
