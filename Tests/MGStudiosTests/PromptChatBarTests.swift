import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// A prompt chat's bar (the MetalGraphics chat's, phase 5.4), headless: folded, its count, status and spend; opened,
/// the run's checklist and tries.
@MainActor
final class PromptChatBarTests: XCTestCase {
    private func store() -> (PromptChatBarModel, PromptEngineStore) {
        let bar = PromptChatBarModel()
        bar.shown = true
        bar.title = "2 tries"
        bar.status = "Judging try 2…"
        bar.spent = "Drafts $0.02"
        let engine = PromptEngineStore()
        engine.run.status = "Judging try 2…"
        engine.run.hasChecklist = true
        engine.setChecklist(["one fox", "snow", "dawn light"], width: 560)
        let t = EngineTryItem(id: "try:1")
        t.title = "Try 1"
        t.verdict = "needsWork"
        t.detail = "SDXL · seed 7 · $0.012"
        t.issues = ["the fox is cut at the tail"]
        t.actions = [EngineTryButton(title: "Copy Prompt"), EngineTryButton(title: "Animate")]
        engine.lists.setList("tries", ["try:1"], items: [("try:1", t)])
        return (bar, engine)
    }

    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

    func testFoldedThenOpen() {
        let (bar, engine) = self.store()
        let h = UIHarness(size: float2(640, 520)) { PromptChatBar(bar: bar, engine: engine) }
        h.settle()
        var shown = self.texts(h)
        XCTAssertTrue(shown.contains("2 tries") && shown.contains("Judging try 2…") && shown.contains("Drafts $0.02"))
        XCTAssertFalse(shown.contains("Try 1"), "folded: no tries")
        bar.open = true
        h.settle()
        shown = self.texts(h)
        for text in ["Checklist", "one fox", "Try 1", "the fox is cut at the tail", "Copy Prompt"] {
            XCTAssertTrue(shown.contains(text), "open: shows \(text)")
        }
        bar.shown = false
        h.settle()
        XCTAssertFalse(self.texts(h).contains("2 tries"), "nothing to show: nothing")
    }

    func testItLooksAsRecorded() {
        let (bar, engine) = self.store()
        bar.open = true
        let h = UIHarness(size: float2(640, 460)) { PromptChatBar(bar: bar, engine: engine) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-chat-bar-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-chat-bar-dark", testCase: self)
    }
}
