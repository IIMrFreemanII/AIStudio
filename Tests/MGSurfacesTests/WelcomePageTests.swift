import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The welcome page, headless: a start card and a recent ask for what they open, Return sends the idea, the Workflow
/// card's menu, and the layout light and dark, with recents and without.
@MainActor
final class WelcomePageTests: XCTestCase {
    private func store(recents: Bool = true) -> WelcomeStore {
        let store = WelcomeStore()
        store.model.agentReady = true
        store.model.note = "The Studio Agent takes it from there: it opens what's needed and asks before anything costs money."
        guard recents else {
            store.setRecents(columns: [:], made: [])
            return store
        }
        func item(_ id: String, _ title: String, _ detail: String, _ symbol: String) -> WelcomeItem {
            let item = WelcomeItem(id: id)
            item.title = title
            item.detail = detail
            item.icon = WelcomeIcons.symbol(symbol, size: 14)
            return item
        }
        let chat = item("chat:1", "A red fox at dawn", "Prompt chat · 2 hours ago", "wand.and.stars")
        let movie = item("movie:1", "The Lighthouse", "Keyframes · yesterday", "film")
        let flow = item("workflow:Portraits", "Portraits", "Saved · last week", "point.3.connected.trianglepath.dotted")
        flow.picture = Self.swatch(.systemOrange)
        flow.hasPicture = true
        let made = (0..<3).map { i -> WelcomeItem in
            let m = WelcomeItem(id: "made:/tmp/\(i).png")
            m.title = "Portraits · \(i + 1)"
            m.picture = Self.swatch([NSColor.systemBlue, .systemTeal, .systemPink][i])
            m.hasPicture = true
            m.badge = i == 1 ? "video" : ""
            return m
        }
        store.setRecents(columns: ["chats": [chat], "movies": [movie], "objects": [], "workflows": [flow]], made: made)
        return store
    }

    private static func swatch(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        image.unlockFocus()
        return image
    }

    private func asking(_ store: WelcomeStore) -> (XCTestExpectation, () -> [WelcomeAction]) {
        var asked: [WelcomeAction] = []
        let done = expectation(description: "asked")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        return (done, { asked })
    }

    private func click(_ h: UIHarness, _ item: WelcomeItem?) throws {
        let f = try XCTUnwrap(item?.frame)
        XCTAssertGreaterThan(f.z, 0)
        h.click(at: float2(f.x, f.y) + float2(f.z, f.w) * 0.5)
    }

    func testAStartCardAsksForWhatItStarts() throws {
        let store = self.store()
        let (done, asked) = self.asking(store)
        let h = UIHarness(size: float2(960, 900)) { WelcomePage(store: store) }
        h.settle()
        try self.click(h, store.item("start:movie"))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked(), [.start("movie")])
    }

    func testARecentAsksToOpen() throws {
        let store = self.store()
        let (done, asked) = self.asking(store)
        let h = UIHarness(size: float2(960, 900)) { WelcomePage(store: store) }
        h.settle()
        try self.click(h, store.item("chat:1"))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked(), [.recent("chat:1")])
    }

    func testReturnSendsTheIdea() throws {
        let store = self.store()
        let (done, asked) = self.asking(store)
        let h = UIHarness(size: float2(960, 900)) { WelcomePage(store: store) }
        h.settle()
        let f = store.model.askFrame
        XCTAssertGreaterThan(f.z, 0)
        h.click(at: float2(f.x + 20, f.y + f.w * 0.5))
        h.type("  a red fox ")
        h.press(.return)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked(), [.ask("a red fox")])
    }

    func testTheWorkflowCardOpensItsMenu() throws {
        let store = self.store()
        let h = UIHarness(size: float2(960, 900)) { WelcomePage(store: store) }
        h.settle()
        try self.click(h, store.item("start:workflow"))
        h.settle()
        let shown = Set(h.overlayAll(Text.self).map(\.text))
        XCTAssertTrue(shown.isSuperset(of: ["Blank Workflow", "From a Preset…", "Open…"]), "its menu: \(shown)")
    }

    func testItLooksAsRecorded() {
        for (name, recents) in [("welcome-page", true), ("welcome-page-empty", false)] {
            let store = self.store(recents: recents)
            let h = UIHarness(size: float2(960, 800)) { WelcomePage(store: store) }
            defer { h.context.setTheme(.light) }
            for theme in [("light", Theme.light), ("dark", Theme.dark)] {
                h.context.setTheme(theme.1)
                h.settle()
                assertSnapshot(h.snapshot(), named: "\(name)-\(theme.0)", testCase: self)
            }
        }
    }
}
