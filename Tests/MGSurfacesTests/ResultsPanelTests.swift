import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The results pane and the viewer, headless: what each shows, the strip, and what a click asks for.
@MainActor
final class ResultsPanelTests: XCTestCase {
    private func picture(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.8))
        ctx.fillEllipse(in: CGRect(x: 55, y: 25, width: 50, height: 50))
        return ctx.makeImage()!
    }

    private func store() -> ResultsStore {
        let store = ResultsStore()
        let a = self.picture(0.9, 0.45, 0.2), b = self.picture(0.2, 0.5, 0.9)
        store.model.shows = .image
        store.model.title = "fox-0001.png"
        store.model.image = ImageManager.shared.texture(for: a)
        store.model.canReveal = true
        store.model.canOpenViewer = true
        store.model.showsStrip = true
        store.setThumbs([a, b].enumerated().map { i, image in
            let item = ResultThumbItem(id: "r\(i)")
            item.image = NSImage(cgImage: image, size: NSSize(width: 160, height: 100))
            item.selected = i == 0
            return item
        })
        return store
    }

    func testThePaneShowsItsResultAndAStripClickAsksToShowOne() throws {
        let store = self.store()
        var asked: [ResultsAction] = []
        let done = expectation(description: "show")
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(640, 360)) { ResultsPanel(store: store) }
        h.settle()
        XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == "fox-0001.png" })
        XCTAssertNotNil(h.all(ImageViewer.self).first(where: \.mounted))
        let thumbs = h.all(MetalGraphicsLib.Image.self).filter { $0.mounted && $0.getSize().x == 44 }
        XCTAssertEqual(thumbs.count, 2)
        let second = try XCTUnwrap(thumbs.last)
        h.click(at: second.position + float2(22, 22))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.show("r1")])
    }

    func testCollapsedItIsItsTitleBar() {
        let store = ResultsStore()
        store.model.collapsed = true
        let h = UIHarness(size: float2(640, 32)) { ResultsPanel(store: store) }
        h.settle()
        XCTAssertTrue(h.all(Text.self).contains { $0.mounted && $0.text == "None yet · ⌘↩ runs this workflow" })
        XCTAssertNil(h.all(ImageViewer.self).first(where: \.mounted))
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(640, 360)) { ResultsPanel(store: self.store()) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "results-pane-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "results-pane-dark", testCase: self)
    }

    func testTheViewerLooksAsRecorded() {
        let store = ResultsStore()
        store.viewer.shown = true
        store.viewer.shows = .image
        store.viewer.title = "fox-0001.png"
        store.viewer.position = "2 of 5"
        store.viewer.size = "160 × 100"
        store.viewer.pixels = SIMD2(160, 100)
        store.viewer.image = ImageManager.shared.texture(for: self.picture(0.3, 0.7, 0.4))
        store.viewer.canPrevious = true
        store.viewer.canReveal = true
        let h = UIHarness(size: float2(900, 560)) { ViewerPanel(store: store) }
        h.context.setTheme(.dark)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "viewer-dark", testCase: self)
    }
}
