import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The inspector, headless: rows of each kind drawn from the store, and what the user's input writes to them (the
/// bridge reads those writes and makes the edit).
@MainActor
final class InspectorPanelTests: XCTestCase {
    private func row(_ id: String, _ kind: InspectorRowKind, _ label: String, value: String = "",
                     options: [InspectorOption] = [], isOn: Bool = false, number: Int = 0) -> InspectorRowItem {
        let item = InspectorRowItem(id: id)
        item.kind = kind
        item.label = label
        item.value = value
        item.options = options
        item.isOn = isOn
        item.number = number
        return item
    }

    private func store() -> InspectorStore {
        let store = InspectorStore()
        store.setRows([
            self.row("node", .header, "Sampler"),
            self.row("node.title", .text, "Title", value: "My Sampler"),
            self.row("node.type", .info, "Type", value: "Sampler"),
            self.row("in.seed", .seed, "seed", value: "4821"),
            self.row("in.steps", .number, "steps", value: "20"),
            self.row("in.sampler", .choice, "sampler", value: "euler",
                     options: [InspectorOption("euler", "euler"), InspectorOption("dpm", "dpm++ 2m")]),
            self.row("in.tiled", .toggle, "tiled"),
            self.row("run.batch", .stepper, "Batch", value: "2 runs", number: 2),
            self.row("x.tools", .buttons, "", options: [InspectorOption("enhance", "Enhance"), InspectorOption("describe", "Describe Image", enabled: false)]),
            self.row("x.note", .note, "", value: "{a|b|c} picks one option per run."),
        ])
        return store
    }

    func testItDrawsEachRowAndTheTreeWritesWhatTheUserDoes() throws {
        let store = self.store()
        let h = UIHarness(size: float2(330, 520)) { InspectorPanel(store: store) }
        h.settle()
        let texts = h.all(Text.self).filter(\.mounted).map(\.text)
        for text in ["Sampler", "Title", "seed", "steps", "euler", "tiled", "Batch", "Enhance", "Random"] {
            XCTAssertTrue(texts.contains(text), "shows \(text): \(texts)")
        }
        // The switch writes isOn.
        // Its switch is at the row's trailing end: the panel is 330 wide with 12 round its rows.
        let tiled = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "tiled" })
        h.click(at: float2(330 - 12 - 16, tiled.position.y + tiled.size.y * 0.5))
        h.settle()
        XCTAssertTrue(store.item("in.tiled")!.isOn)
        // A button writes its id.
        let enhance = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "Enhance" })
        h.click(at: enhance.position + enhance.size * 0.5)
        h.settle()
        XCTAssertEqual(store.item("x.tools")!.pressed, "enhance")
        // The menu lists the options and a pick writes the value.
        let menu = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "euler" })
        h.click(at: menu.position + menu.size * 0.5)
        h.settle()
        let option = try XCTUnwrap(h.overlayAll(Text.self).first { $0.text == "dpm++ 2m" })
        h.click(at: option.position + float2(4, 4))
        h.settle()
        XCTAssertEqual(store.item("in.sampler")!.value, "dpm")
        // Return in a field advances its commits.
        // The steps field, 170 wide at the row's trailing end.
        let steps = try XCTUnwrap(h.all(Text.self).first { $0.mounted && $0.text == "steps" })
        h.click(at: float2(330 - 12 - 85, steps.position.y + steps.size.y * 0.5))
        h.press(.return)
        XCTAssertEqual(store.item("in.steps")!.commits, 1)
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(330, 520)) { InspectorPanel(store: self.store()) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "inspector-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "inspector-dark", testCase: self)
    }
}
