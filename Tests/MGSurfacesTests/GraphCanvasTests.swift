import GraphRuntime
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The workflow canvas, headless: a level of the graph as cards (`GraphCards`), and what the canvas asks the app for.
@MainActor
final class GraphCanvasTests: XCTestCase {
    static let loader = NodeSchema(type: "LoadModel", displayName: "Load Model", category: "loaders",
                                   inputs: [InputSpec("path", .string, default: .string("qwen"))],
                                   outputs: [OutputSpec("model", .model)])
    static let encode = NodeSchema(type: "TextEncode", displayName: "Text Encode", category: "conditioning",
                                   inputs: [InputSpec("model", .model),
                                            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true))],
                                   outputs: [OutputSpec("conditioning", .conditioning)])
    static let sampler = NodeSchema(type: "Sampler", displayName: "Sampler", category: "sampling",
                                    inputs: [InputSpec("model", .model), InputSpec("positive", .conditioning),
                                             InputSpec("seed", .int, default: .int(1)),
                                             InputSpec("steps", .int, default: .int(0), zeroLabel: "auto"),
                                             InputSpec("sampler", .string, default: .string("euler"), widget: .choice(["euler", "dpm"])),
                                             InputSpec("tiled", .bool, default: .bool(false))],
                                    outputs: [OutputSpec("image", .image)])
    static let save = NodeSchema(type: "SaveImage", displayName: "Save Image", category: "image",
                                 inputs: [InputSpec("images", .image)], outputs: [], isOutput: true)
    static let schemas = [loader, encode, sampler, save].reduce(into: [String: NodeSchema]()) { $0[$1.type] = $1 }

    static let graph: Graph = {
        var g = Graph(nodes: [
            GraphNode(id: "model", type: "LoadModel", position: GraphPoint(x: 0, y: 100)),
            GraphNode(id: "encode", type: "TextEncode", inputs: ["model": .link(node: "model", output: "model"),
                                                                 "prompt": .value(.string("a fox in snow"))],
                      position: GraphPoint(x: 300, y: 0)),
            GraphNode(id: "sampler", type: "Sampler", inputs: ["model": .link(node: "model", output: "model"),
                                                               "positive": .link(node: "encode", output: "conditioning")],
                      position: GraphPoint(x: 600, y: 60)),
            GraphNode(id: "reroute1", type: Graph.rerouteType, inputs: ["in": .link(node: "sampler", output: "image")],
                      position: GraphPoint(x: 900, y: 100)),
            GraphNode(id: "save", type: "SaveImage", inputs: ["images": .link(node: "reroute1", output: "out")],
                      position: GraphPoint(x: 1000, y: 60)),
            GraphNode(id: "note", type: Graph.noteType, inputs: ["text": .value(.string("Keep seed 1."))],
                      position: GraphPoint(x: 300, y: 260)),
        ])
        g.groups = [GraphGroup(id: "group1", title: "Output", x: 880, y: 20, width: 400, height: 300, color: "green")]
        return g
    }()

    static func context(showModelWires: Bool = true) -> GraphCards.Context {
        var c = GraphCards.Context(
            schema: { schemas[$0.type] },
            resolvedType: { node, output in
                if node == "reroute1" { return .image }
                return graph[node].flatMap { schemas[$0.type] }?.output(output)?.type
            }
        )
        c.showModelWires = showModelWires
        c.states["sampler"] = .running(step: 3, total: 20)
        return c
    }

    func testALevelBecomesCardsWiresAndAGroup() {
        let cards = GraphCards.make(Self.graph, Self.context())
        XCTAssertEqual(cards.nodes.map(\.id), ["model", "encode", "sampler", "reroute1", "save", "note"])
        let sampler = cards.nodes[2].content
        XCTAssertEqual(sampler.inputs.map(\.name), ["model", "positive"], "linked or not scalar: sockets")
        XCTAssertEqual(sampler.widgets.map(\.key), ["seed", "steps", "sampler", "tiled"])
        XCTAssertEqual(sampler.widgets[1].value, "auto", "0 as the zero label")
        XCTAssertEqual(sampler.widgets[2].control, .menu(["euler", "dpm"]))
        XCTAssertEqual(sampler.widgets[3].control, .toggle(false))
        XCTAssertEqual(sampler.state, .running(step: 3, total: 20))
        XCTAssertEqual(sampler.hue, .indigo)
        XCTAssertEqual(cards.nodes[1].content.widgets.first?.lines, 3, "a multiline prompt's preview")
        XCTAssertEqual(cards.nodes[3].content.kind, .reroute)
        XCTAssertEqual(cards.nodes[3].content.outputs.first?.type, "IMAGE", "a Reroute takes the type through it")
        XCTAssertEqual(cards.nodes[4].content.preview?.placement, .inside, "Save shows its result in the card")
        XCTAssertEqual(cards.nodes[5].content.kind, .note)
        XCTAssertEqual(cards.nodes[5].content.text, "Keep seed 1.")
        XCTAssertEqual(Set(cards.links), [
            NodeGraphLink(from: "model", 0, to: "encode", 0), NodeGraphLink(from: "model", 0, to: "sampler", 0),
            NodeGraphLink(from: "encode", 0, to: "sampler", 1), NodeGraphLink(from: "sampler", 0, to: "reroute1", 0),
            NodeGraphLink(from: "reroute1", 0, to: "save", 0),
        ])
        XCTAssertEqual(cards.inputNames["sampler"], ["model", "positive"])
        XCTAssertEqual(cards.outputNames["reroute1"], ["out"])
        XCTAssertEqual(cards.groups.first?.hue, .green)
        // The library's sizes are AIStudio's: header 28, two socket rows, four widgets, padding 8.
        XCTAssertEqual(cards.nodes[2].size, SIMD2(250, 28 + 2 * 24 + 4 * 24 + 8))
    }

    func testWithModelWiresHiddenAnInputNamesItsSource() {
        let cards = GraphCards.make(Self.graph, Self.context(showModelWires: false))
        XCTAssertEqual(cards.nodes[2].content.inputs.first?.name, "⟵ Load Model")
    }

    func testTypedValuesReadAsTheirInputsType() {
        let steps = Self.sampler.input("steps")!
        XCTAssertEqual(GraphCards.parse("auto", steps), .int(0))
        XCTAssertEqual(GraphCards.parse("30", steps), .int(30))
        XCTAssertNil(GraphCards.parse("many", steps))
        XCTAssertEqual(GraphCards.parse("0,75", InputSpec("denoise", .float)), .double(0.75))
        XCTAssertEqual(GraphCards.format(.double(7), InputSpec("cfg", .float)), "7")
        XCTAssertEqual(GraphCards.format(.double(0.75), InputSpec("cfg", .float)), "0.75")
    }

    private func store() -> EditorStore {
        let store = EditorStore(model: EditorModel())
        let cards = GraphCards.make(Self.graph, Self.context())
        store.model.nodes = cards.nodes
        store.model.links = cards.links
        store.model.groups = cards.groups
        store.model.viewport = NodeGraphViewport(offset: SIMD2(20, 40), zoom: 0.7)
        return store
    }

    func testEditsAndMenusGoToTheApp() throws {
        let store = self.store()
        var asked: [EditorAction] = []
        let moved = expectation(description: "move")
        store.setActions(perform: { action in
            asked.append(action)
            if case .edit(.move) = action { moved.fulfill() }
        })
        let h = UIHarness(size: float2(1000, 600)) { GraphCanvas(store: store) }
        h.settle()
        // The Load Model card, at graph (0, 100): view (20, 110) at zoom 0.7.
        h.drag(from: float2(80, 120), to: float2(160, 200))
        wait(for: [moved], timeout: 2)
        guard case .edit(.move(let move))? = asked.last else { return XCTFail("\(asked)") }
        XCTAssertEqual(move.start["model"], SIMD2(0, 100))
        XCTAssertEqual(store.model.selection.nodes, ["model"], "the selection is written to the model")
        // A right click on the canvas offers its menu.
        h.rightClick(at: float2(500, 560))
        h.settle()
        let add = try XCTUnwrap(h.overlayAll(Text.self).first { $0.text == "Add Node…" })
        let added = expectation(description: "add")
        store.setActions(perform: { action in
            asked.append(action)
            if case .addNode = action { added.fulfill() }
        })
        h.click(at: add.position + float2(4, 4))
        wait(for: [added], timeout: 2)
    }

    func testTheNodeSearchListsWhatTheBridgeFound() {
        let store = self.store()
        let items = ["Sampler", "SaveImage"].map { id -> PaletteItem in
            let item = PaletteItem(id: id)
            item.displayName = id == "Sampler" ? "Sampler" : "Save Image"
            item.category = id == "Sampler" ? "sampling" : "image"
            return item
        }
        store.setPalette(items)
        let h = UIHarness(size: float2(420, 360)) { NodePaletteSheet(store: store) }
        h.settle()
        let texts = h.all(Text.self).filter(\.mounted).map(\.text)
        XCTAssertTrue(texts.contains("Sampler") && texts.contains("Save Image"), "\(texts)")
    }

    func testItLooksAsRecorded() {
        let h = UIHarness(size: float2(1000, 520)) { GraphCanvas(store: self.store()) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "graph-canvas-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "graph-canvas-dark", testCase: self)
    }
}
