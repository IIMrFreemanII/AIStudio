import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The MetalGraphics Preview panel and the store it reads, headless (no window): `UIHarness` runs the tree on the
/// test's thread with synthetic input.
@MainActor
final class PreviewPanelTests: XCTestCase {
    private func tab(_ name: String, active: Bool = false, dirty: Bool = false) -> TabSummary {
        TabSummary(id: UUID(), name: name, isDirty: dirty, isActive: active)
    }

    func testStoreAdvancesItsRevisionOnlyOnAChange() {
        let store = TabsStore()
        let tabs = [tab("One", active: true)]
        store.set(tabs)
        store.set(tabs)
        XCTAssertEqual(store.revision, 1)
        store.set(tabs + [tab("Two")])
        XCTAssertEqual(store.revision, 2)
    }

    func testPanelListsTheTabsAndFollowsTheStore() {
        let store = TabsStore()
        let one = tab("One", active: true), two = tab("Two", dirty: true)
        store.set([one, two])
        let h = UIHarness(size: float2(320, 400)) { PreviewPanel(store: store) }
        XCTAssertEqual(h.all(ListRow.self).map(\.label), ["One", "Two"])
        XCTAssertEqual(h.all(ListRow.self).map(\.isSelected), [true, false])
        XCTAssertTrue(h.all(Text.self).contains { $0.text == "2 tabs" })

        // A rename and another tab in front reach the rows.
        store.set([TabSummary(id: one.id, name: "Renamed", isDirty: false, isActive: false),
                   TabSummary(id: two.id, name: "Two", isDirty: true, isActive: true), tab("Three")])
        XCTAssertNotNil(h.settle())
        XCTAssertEqual(h.all(ListRow.self).map(\.label), ["Renamed", "Two", "Three"])
        XCTAssertEqual(h.all(ListRow.self).map(\.isSelected), [false, true, false])
        XCTAssertTrue(h.all(Text.self).contains { $0.text == "3 tabs" })
    }

    func testNewTabAndRowClicksGoToTheApp() {
        let store = TabsStore()
        let one = tab("One", active: true), two = tab("Two")
        store.set([one, two])
        let newTab = expectation(description: "New Tab"), selected = expectation(description: "select")
        var selectedID: UUID?
        store.setActions(TabsStore.Actions(newTab: { newTab.fulfill() }, select: { id in
            selectedID = id
            selected.fulfill()
        }))
        let h = UIHarness(size: float2(320, 400)) { PreviewPanel(store: store) }
        let buttons = h.all(HittableView.self)
        h.click(on: buttons[0])  // New Tab, above the rows
        h.click(on: buttons[2])  // the second row
        wait(for: [newTab, selected], timeout: 2)
        XCTAssertEqual(selectedID, two.id)
    }
}
