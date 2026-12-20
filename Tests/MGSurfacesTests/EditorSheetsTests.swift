import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The editor's sheets, headless: the mask editor paints and takes strokes back, the XY plot asks to queue.
@MainActor
final class EditorSheetsTests: XCTestCase {
    private func picture() -> CGImage {
        let ctx = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.45, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.8, blue: 0.3, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 110, y: 60, width: 80, height: 80))
        return ctx.makeImage()!
    }

    private func maskStore() -> SheetsStore {
        let store = SheetsStore()
        store.mask.image = ImageManager.shared.texture(for: self.picture())
        store.mask.shown = true
        return store
    }

    private func text(_ label: String, _ h: UIHarness) -> Text? {
        h.all(Text.self).first { $0.mounted && $0.text == label }
    }

    func testADragPaintsAStrokeUndoTakesItBackAndUseMaskAsks() throws {
        let store = self.maskStore()
        var asked: [SheetsAction] = []
        let used = expectation(description: "use")
        store.setActions(perform: { action in
            asked.append(action)
            used.fulfill()
        })
        let h = UIHarness(size: float2(760, 640)) { MaskEditorPanel(store: store) }
        h.settle()
        let painter = try XCTUnwrap(h.all(MaskPainter.self).first(where: \.mounted))
        let frame = painter.imageFrame
        let start = painter.hitPosition + frame.origin + frame.size * 0.3
        h.drag(from: start, to: start + frame.size * 0.3)
        h.settle()
        XCTAssertEqual(store.mask.strokes.count, 1)
        XCTAssertFalse(store.mask.strokes[0].erase)
        let undo = try XCTUnwrap(self.text("Undo Stroke", h))
        h.click(at: undo.position + undo.size * 0.5)
        h.settle()
        XCTAssertTrue(store.mask.strokes.isEmpty)
        // Nothing to use now; paint again, then Use Mask asks main to save it.
        h.drag(from: start, to: start + frame.size * 0.2)
        h.settle()
        let use = try XCTUnwrap(self.text("Use Mask", h))
        h.click(at: use.position + use.size * 0.5)
        wait(for: [used], timeout: 2)
        XCTAssertEqual(asked, [.useMask])
    }

    private func plotStore(ready: Bool) -> SheetsStore {
        let store = SheetsStore()
        let p = store.plot
        p.candidates = [
            PlotCandidate(key: "4\u{1F}seed", label: "Sampler · seed", isText: false),
            PlotCandidate(key: "4\u{1F}steps", label: "Sampler · steps", isText: false),
            PlotCandidate(key: "2\u{1F}text", label: "Text Encode · text", isText: true),
        ]
        p.xKey = "4\u{1F}seed"
        p.xText = ready ? "42-45" : "lots"
        p.xPrompt = "1-4, 7  or  4-12:4"
        p.xInfo = ready ? "42 · 43 · 44 · 45" : "“lots” is not a number"
        p.xFailed = !ready
        p.summary = ready ? "4 × 1 = 4 images" : ""
        p.ready = ready
        p.shown = true
        return store
    }

    func testQueuePlotAsksWhenTheAxesRead() throws {
        let store = self.plotStore(ready: true)
        var asked: [SheetsAction] = []
        let queued = expectation(description: "queue")
        store.setActions(perform: { action in
            asked.append(action)
            queued.fulfill()
        })
        let h = UIHarness(size: float2(540, 560)) { PlotPanel(store: store) }
        h.settle()
        XCTAssertNotNil(self.text("42 · 43 · 44 · 45", h))
        XCTAssertNotNil(self.text("4 × 1 = 4 images", h))
        let queue = try XCTUnwrap(self.text("Queue Plot", h))
        h.click(at: queue.position + queue.size * 0.5)
        wait(for: [queued], timeout: 2)
        XCTAssertEqual(asked, [.queuePlot])
    }

    func testTheSheetsLookAsRecorded() {
        let mask = UIHarness(size: float2(760, 640)) { MaskEditorPanel(store: self.maskStore()) }
        let plot = UIHarness(size: float2(540, 560)) { PlotPanel(store: self.plotStore(ready: true)) }
        defer {
            mask.context.setTheme(.light)
            plot.context.setTheme(.light)
        }
        for theme in [("light", Theme.light), ("dark", Theme.dark)] {
            mask.context.setTheme(theme.1)
            mask.settle()
            assertSnapshot(mask.snapshot(), named: "mask-editor-\(theme.0)", testCase: self)
            plot.context.setTheme(theme.1)
            plot.settle()
            assertSnapshot(plot.snapshot(), named: "plot-sheet-\(theme.0)", testCase: self)
        }
    }

    func testTheCostSheetLooksAsRecorded() {
        let store = SheetsStore()
        let g = store.gate
        g.title = "Upscale 4 images"
        g.plans = [
            CostGatePlan(id: "a", parallel: 1, title: "One GPU each · ≈ $0.08 · done in ~4:00", help: ""),
            CostGatePlan(id: "b", parallel: 2, title: "Up to 2 GPUs at once · ≈ $0.11 · done in ~2:30", help: ""),
        ]
        g.chosen = 1
        g.lines = [
            CostGateLine(id: "l1", label: "Upscale ×4", count: "4", gpu: "L4", time: "4:00", cost: "$0.08"),
            CostGateLine(id: "l2", label: "Load the model", count: "1", gpu: "L4", time: "0:40", cost: "$0.01"),
        ]
        g.totalTime = "4:40"
        g.totalCost = "≈ $0.09"
        g.notes = "• Prices are estimates."
        g.runTitle = "Run (≈ $0.09)"
        let h = UIHarness(size: float2(560, 420)) { CostGatePanel(store: store) }
        defer { h.context.setTheme(.light) }
        for theme in [("light", Theme.light), ("dark", Theme.dark)] {
            h.context.setTheme(theme.1)
            h.settle()
            assertSnapshot(h.snapshot(), named: "cost-gate-\(theme.0)", testCase: self)
        }
    }
}
