import Foundation
import GraphRuntime
import MetalGraphicsLib

/// A workflow level as the library's `NodeGraph` draws it: each `GraphNode` a card (a Reroute's pill, a note), each
/// link a wire, each group a group, and the tables that turn the graph's edits back into input and output names.
/// Pure: the editor's bridge makes it on main from the tab, and the tests from fixtures.
public struct GraphCards: Sendable, Equatable {
    public var nodes: [NodeGraphNode] = []
    public var links: [NodeGraphLink] = []
    public var groups: [NodeGraphGroup] = []
    /// Each card's input sockets, by index: the input names they stand for.
    public var inputNames: [String: [String]] = [:]
    /// Each card's outputs, by index.
    public var outputNames: [String: [String]] = [:]
    /// Each card's widgets, by key (the input name): what a typed value is parsed as.
    public var widgetSpecs: [String: [String: InputSpec]] = [:]
    /// The cards that are subgraph instances: a double click enters them.
    public var subgraphs: Set<String> = []

    public init() {}

    /// What a level needs besides its graph: the schemas, the run, and the settings that change how cards look.
    public struct Context {
        public var schema: (GraphNode) -> NodeSchema?
        /// The type a link from `node`.`output` carries, looking through Reroutes.
        public var resolvedType: (String, String) -> SocketType?
        public var states: [String: NodeCardState] = [:]
        public var statuses: [String: String] = [:]
        /// Result wells inside Save and Preview cards, by node id: the image, or nil for an empty well.
        public var results: [String: BitmapTexture?] = [:]
        /// The live step image hanging under a sampler while it runs.
        public var live: (node: String, image: BitmapTexture)?
        /// Inside a subgraph: inputs fed from outside (node → input → port) and outputs exposed (node → output → port).
        public var boundInputs: [String: [String: String]] = [:]
        public var exposedOutputs: [String: [String: String]] = [:]
        /// Model wires drawn (View ▸ Model Wires). Off, a linked model input names its source.
        public var showModelWires = true
        /// A library input's choices (the installed LoRAs…), for its menu; nil shows the value only.
        public var libraryOptions: (GraphNode, InputSpec) -> [String]? = { _, _ in nil }

        public init(schema: @escaping (GraphNode) -> NodeSchema?, resolvedType: @escaping (String, String) -> SocketType?) {
            self.schema = schema
            self.resolvedType = resolvedType
        }
    }

    /// The output nodes that show their result inside the card, and the well's height (AIStudio's `NodeLayout`).
    public static let resultTypes: Set<String> = [
        "SaveImage", "PreviewImage", "SaveVideo", "PreviewVideo", "SaveAudio", "PreviewAudio", "SaveModel3D", "PreviewModel3D",
    ]
    public static let resultHeight: Float = 170

    public static func make(_ level: Graph, _ context: Context) -> GraphCards {
        var cards = GraphCards()
        // Sockets first, so links can name them by index.
        var schemas: [String: NodeSchema] = [:]
        for node in level.nodes { schemas[node.id] = context.schema(node) }
        for node in level.nodes {
            let position = SIMD2(Float(node.position?.x ?? 0), Float(node.position?.y ?? 0))
            let content: NodeCardContent
            if node.type == Graph.rerouteType {
                var type = SocketType.any
                if case .link(let src, let out)? = node.inputs["in"] { type = context.resolvedType(src, out) ?? .any }
                content = .reroute(node.title ?? "Reroute", hue: Self.hue(type), type: Self.typeName(type))
                cards.inputNames[node.id] = ["in"]
                cards.outputNames[node.id] = ["out"]
            } else if node.type == Graph.noteType {
                var text = ""
                if case .value(.string(let s))? = node.inputs["text"] { text = s }
                content = .note(node.title ?? "Note", text: text)
            } else if let schema = schemas[node.id] {
                content = Self.card(node, schema, level: level, schemas: schemas, context, into: &cards)
                if node.type == Graph.subgraphType { cards.subgraphs.insert(node.id) }
            } else {
                content = NodeCardContent(title: "Unknown node type “\(node.type)”", hue: .red, status: nil)
            }
            cards.nodes.append(NodeGraphNode(node.id, at: position, content))
        }
        for node in level.nodes {
            guard let inputs = cards.inputNames[node.id] else { continue }
            for (i, name) in inputs.enumerated() {
                guard case .link(let src, let out)? = node.inputs[name], let outputs = cards.outputNames[src],
                      let o = outputs.firstIndex(of: out) else { continue }
                cards.links.append(NodeGraphLink(from: src, o, to: node.id, i))
            }
        }
        cards.groups = (level.groups ?? []).map { g in
            NodeGraphGroup(
                g.id, title: g.title, at: SIMD2(Float(g.x), Float(g.y)), size: SIMD2(Float(g.width), Float(g.height)),
                hue: Self.groupHue(g.color)
            )
        }
        return cards
    }

    private static func card(
        _ node: GraphNode, _ schema: NodeSchema, level: Graph, schemas: [String: NodeSchema], _ context: Context,
        into cards: inout GraphCards
    ) -> NodeCardContent {
        let bound = context.boundInputs[node.id] ?? [:]
        let exposed = context.exposedOutputs[node.id] ?? [:]
        var sockets: [NodeSocket] = []
        var inputNames: [String] = []
        var widgets: [NodeWidget] = []
        var specs: [String: InputSpec] = [:]
        for spec in schema.inputs {
            let link: (String, String)? = if case .link(let src, let out)? = node.inputs[spec.name] { (src, out) } else { nil }
            if spec.type.isScalar && link == nil {
                widgets.append(Self.widget(node, spec, context))
                specs[spec.name] = spec
                continue
            }
            var type = spec.type
            if type == .any, let (src, out) = link { type = context.resolvedType(src, out) ?? .any }
            var name = spec.name
            if let port = bound[spec.name] {
                name = "\(spec.name) ← \(port)"
            } else if !context.showModelWires, type == .model, let (src, _) = link, let source = level[src] {
                // The model wire is hidden: the input names where it comes from.
                name = "⟵ \(source.title ?? schemas[src]?.displayName ?? src)"
            }
            sockets.append(NodeSocket(name, hue: Self.hue(type), type: Self.typeName(spec.type)))
            inputNames.append(spec.name)
        }
        var outputs: [NodeSocket] = []
        for spec in schema.outputs {
            let name = exposed[spec.name].map { "\($0) ← \(spec.name)" } ?? spec.name
            let type = spec.type == .any ? (context.resolvedType(node.id, spec.name) ?? .any) : spec.type
            outputs.append(NodeSocket(name, hue: Self.hue(type), type: Self.typeName(type)))
        }
        cards.inputNames[node.id] = inputNames
        cards.outputNames[node.id] = schema.outputs.map(\.name)
        cards.widgetSpecs[node.id] = specs
        var preview: NodeCardPreview?
        if Self.resultTypes.contains(schema.type) {
            preview = NodeCardPreview(context.results[node.id] ?? nil, height: Self.resultHeight, placement: .inside)
        } else if let live = context.live, live.node == node.id {
            preview = NodeCardPreview(live.image, height: 200, placement: .below)
        }
        return NodeCardContent(
            title: node.title ?? schema.displayName, hue: Self.categoryHue(schema.category), inputs: sockets, outputs: outputs,
            widgets: widgets, status: context.statuses[node.id], isCollapsed: node.isCollapsed, state: context.states[node.id],
            preview: preview
        )
    }

    /// A scalar input's row: a toggle, a field, a menu, or a multiline string's three-line preview.
    static func widget(_ node: GraphNode, _ spec: InputSpec, _ context: Context) -> NodeWidget {
        let value: JSONValue? = if case .value(let v)? = node.inputs[spec.name] { v } else { spec.defaultValue }
        let text = Self.format(value, spec)
        if spec.name == "server" { return NodeWidget(spec.name, text.isEmpty ? "No GPU server" : text, key: spec.name) }
        switch (spec.type, spec.widget) {
        case (.string, .text(multiline: true)?):
            return NodeWidget(spec.name, text.isEmpty ? "Empty \(spec.name)" : text, key: spec.name, lines: 3)
        case (.bool, _):
            return NodeWidget(spec.name, text, key: spec.name, control: .toggle(value == .bool(true)))
        case (_, .choice(let options)?):
            return NodeWidget(spec.name, text, key: spec.name, control: .menu(options))
        case (_, .library?):
            if let options = context.libraryOptions(node, spec), !options.isEmpty {
                return NodeWidget(spec.name, text.isEmpty ? "None" : text, key: spec.name, control: .menu(options))
            }
            return NodeWidget(spec.name, text.isEmpty ? "None" : text, key: spec.name)
        default:
            return NodeWidget(spec.name, text, key: spec.name, control: .field)
        }
    }

    /// A literal as its card shows it: 0 as the input's zero label when it has one, whole doubles without a fraction.
    public static func format(_ value: JSONValue?, _ spec: InputSpec) -> String {
        switch value {
        case nil: return ""
        case .int(let i)?: return i == 0 ? (spec.zeroLabel ?? "0") : String(i)
        case .double(let d)?:
            if d == 0, let label = spec.zeroLabel { return label }
            if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
            return String(format: "%g", d)
        case .bool(let b)?: return b ? "true" : "false"
        case .string(let s)?: return s
        }
    }

    /// What a value typed on a card is, for `spec`: nil when it does not read as one (the edit is refused).
    public static func parse(_ text: String, _ spec: InputSpec) -> JSONValue? {
        let t = text.trimmingCharacters(in: .whitespaces)
        switch spec.type {
        case .int:
            if let label = spec.zeroLabel, t.isEmpty || t.caseInsensitiveCompare(label) == .orderedSame { return .int(0) }
            if let i = Int(t) { return .int(i) }
            if let d = Double(t.replacingOccurrences(of: ",", with: ".")), d == d.rounded() { return .int(Int(d)) }
            return nil
        case .float:
            if let label = spec.zeroLabel, t.isEmpty || t.caseInsensitiveCompare(label) == .orderedSame { return .double(0) }
            return Double(t.replacingOccurrences(of: ",", with: ".")).map(JSONValue.double)
        case .bool:
            return .bool(t == "true")
        default:
            return .string(text)
        }
    }

    /// A socket type as a wire checks it: `*` takes anything.
    public static func typeName(_ type: SocketType) -> String { type == .any ? "*" : type.rawValue }

    /// A socket type's hue, as the app colours its wires.
    public static func hue(_ type: SocketType) -> ThemeHue {
        switch type.rawValue {
        case "MODEL", "CLOUD_LORAS": .purple
        case "CONDITIONING": .orange
        case "LATENT": .pink
        case "IMAGE": .blue
        case "MASK": .green
        case "STRING": .mint
        case "VIDEO": .red
        case "AUDIO": .teal
        case "MODEL3D": .yellow
        default: .gray
        }
    }

    /// A node category's hue, as its card's header has it.
    public static func categoryHue(_ category: String) -> ThemeHue { NodeLibraryStore.hue(category) }

    /// A group's named tint.
    public static func groupHue(_ color: String) -> ThemeHue {
        switch color {
        case "green": .green
        case "yellow": .yellow
        case "red": .red
        case "purple": .purple
        case "gray": .gray
        default: .blue
        }
    }

    /// A group hue's name, as the graph stores it.
    public static func groupColor(_ hue: ThemeHue) -> String {
        switch hue {
        case .green: "green"
        case .yellow: "yellow"
        case .red: "red"
        case .purple: "purple"
        case .gray: "gray"
        default: "blue"
        }
    }

    public static func == (a: GraphCards, b: GraphCards) -> Bool {
        a.nodes == b.nodes && a.links == b.links && a.groups == b.groups && a.inputNames == b.inputNames
            && a.outputNames == b.outputNames && a.subgraphs == b.subgraphs
    }
}
