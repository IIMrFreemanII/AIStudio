import Foundation
import GraphRuntime

/// The Prompt Builder's preview: one picture of a written prompt on the model it was written for. The graph is that
/// model's Cloud GPU node and a Preview Image; inputs not bound here keep the node's defaults.
public enum PromptPreview {
    /// The picture's shape.
    public enum Aspect: String, CaseIterable, Codable, Sendable, Identifiable {
        case portrait, square, landscape
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .portrait: "Portrait"
            case .square: "Square"
            case .landscape: "Landscape"
            }
        }
    }

    /// The node type that draws `model`'s pictures; nil for the video models (the preview draws stills).
    public static func nodeType(_ model: PromptModel) -> String? {
        switch model {
        case .sdxl, .sdxlPony, .sdxlIllustrious: "RemoteSDXL"
        case .sd35: "RemoteSD35"
        case .flux: "RemoteFlux"
        case .chroma: "RemoteChroma"
        case .anima: "RemoteAnima"
        case .qwenImage: "RemoteQwenImage"
        case .minimaxImage: "RemoteH3Image"
        case .wan, .ltx23, .minimaxVideo: nil
        }
    }

    /// The server task of `model`'s node (for prices and timings).
    public static func task(_ model: PromptModel) -> String? {
        switch model {
        case .sdxl, .sdxlPony, .sdxlIllustrious: "sdxl"
        case .sd35: "sd35-large"
        case .flux: "flux1-dev"
        case .chroma: "chroma"
        case .anima: "anima"
        case .qwenImage: "qwen-image"
        case .minimaxImage: "h3-image"
        case .wan, .ltx23, .minimaxVideo: nil
        }
    }

    /// The picture size: around one megapixel.
    public static func size(_ model: PromptModel, aspect: Aspect) -> (width: Int, height: Int) {
        switch aspect {
        case .portrait: return (832, 1216)
        case .square: return (1024, 1024)
        case .landscape: return (1216, 832)
        }
    }

    /// The node takes a library fine-tune in its `model` input.
    public static func takesFineTune(_ model: PromptModel) -> Bool {
        switch model {
        case .sdxl, .sdxlPony, .sdxlIllustrious, .flux, .chroma, .anima, .qwenImage: true
        default: false
        }
    }

    /// The models whose node has a fast mode that skips guidance (Chroma Flash, SD 3.5 Large Turbo, Qwen-Image
    /// Lightning), so it ignores the negative prompt.
    public static let fastModels: Set<PromptModel> = [.chroma, .sd35, .qwenImage]

    /// The video models with a Fast / Quality choice: MiniMax H3 (Turbo LoRA, 8 steps, or 49 steps), Wan 2.2
    /// (Lightning, 4 steps, or 40 steps with guidance) and LTX-2.3 (distilled, 8 steps, or 30 steps with guidance).
    public static let fastVideoModels: Set<PromptModel> = [.minimaxVideo, .wan, .ltx23]

    /// Whether a preview runs `model`'s fast mode: always with the builder's Fast switch on; with it off only when
    /// there is no negative (a negative needs guidance, so it runs in full). nil: the model has no fast mode.
    public static func runsFast(_ model: PromptModel, negative: Bool, fast: Bool) -> Bool? {
        guard fastModels.contains(model) else { return nil }
        return fast || !negative
    }

    /// Slots: prompt, seed, width, height, server; negative where the model reads one; model (a fine-tune) where the
    /// node takes one. nil for the video models.
    ///
    /// Chroma, SD 3.5 and Qwen-Image default to their fast modes, which skip guidance and so ignore the negative
    /// prompt: with a negative they run in full, as the written prompt expects (docs/prompting.md), unless `fast`
    /// (the builder's Fast switch) keeps the fast mode anyway (`runsFast`).
    /// The most LoRAs one preview chains (the same as a character's photos).
    public static let maxLoRAs = 4

    /// `loras`: that many `RemoteLoRA` nodes chained into the node's `loras` input, with slots `lora1`…, and
    /// `lora1_strength`… (`loraValues`).
    public static func template(_ model: PromptModel, negative: Bool, fast: Bool = false, loras: Int = 0) -> MovieTemplate? {
        guard let type = nodeType(model) else { return nil }
        var inputs: [String: NodeInput] = [
            "prompt": .value(.string("")), "seed": .value(.int(0)), "width": .value(.int(1024)),
            "height": .value(.int(1024)), "server": .value(.string("")),
        ]
        var slots: [String: MovieTemplate.Slot] = [:]
        var names = ["prompt", "seed", "width", "height", "server"]
        if model.takesNegative {
            inputs["negative"] = .value(.string(""))
            names.append("negative")
        }
        if let f = runsFast(model, negative: negative, fast: fast) { inputs["fast"] = .value(.bool(f)) }
        if takesFineTune(model) {
            inputs["model"] = .value(.string(""))
            names.append("model")
        }
        for n in names { slots[n] = .init(node: "image", input: n) }
        var nodes = loraChain(takesLoRAs(model) ? loras : 0, into: &inputs, slots: &slots)
        nodes += [
            GraphNode(id: "image", type: type, inputs: inputs, position: GraphPoint(x: 40, y: 40)),
            GraphNode(id: "out", type: "PreviewImage", inputs: ["image": .link(node: "image", output: "image")],
                      position: GraphPoint(x: 420, y: 60)),
        ]
        return MovieTemplate(name: "Prompt preview", graph: Graph(nodes: nodes), slots: slots)
    }

    /// `n` (at most `maxLoRAs`) `RemoteLoRA` nodes chained into `inputs["loras"]`, with slots `lora1`… and
    /// `lora1_strength`….
    static func loraChain(_ n: Int, into inputs: inout [String: NodeInput], slots: inout [String: MovieTemplate.Slot])
        -> [GraphNode] {
        let n = min(max(n, 0), maxLoRAs)
        var nodes: [GraphNode] = []
        for k in stride(from: 1, through: n, by: 1) {
            var l: [String: NodeInput] = ["lora": .value(.string("")), "strength": .value(.double(1))]
            if k > 1 { l["loras"] = .link(node: "lora\(k - 1)", output: "loras") }
            nodes.append(GraphNode(id: "lora\(k)", type: "RemoteLoRA", inputs: l,
                                   position: GraphPoint(x: -320, y: 40 + Double(k - 1) * 160)))
            slots["lora\(k)"] = .init(node: "lora\(k)", input: "lora")
            slots["lora\(k)_strength"] = .init(node: "lora\(k)", input: "strength")
        }
        if n > 0 { inputs["loras"] = .link(node: "lora\(n)", output: "loras") }
        return nodes
    }

    /// The node takes LoRAs (every image model).
    public static func takesLoRAs(_ model: PromptModel) -> Bool { nodeType(model) != nil }

    /// The values of LoRA slots `lora<first>`…: each library id and strength, in order.
    public static func loraValues(_ loras: [(id: String, strength: Double)], first: Int = 1) -> [String: JSONValue] {
        var v: [String: JSONValue] = [:]
        for (i, l) in loras.enumerated() {
            v["lora\(first + i)"] = .string(l.id)
            v["lora\(first + i)_strength"] = .double(l.strength)
        }
        return v
    }

    /// The values for one preview of `written` (the negative is left out where the model reads none).
    public static func values(_ written: WrittenPrompt, model: PromptModel, seed: Int, aspect: Aspect, server: String,
                              fineTune: String?) -> [String: JSONValue] {
        let (w, h) = size(model, aspect: aspect)
        var v: [String: JSONValue] = [
            "prompt": .string(written.prompt), "seed": .int(seed), "width": .int(w), "height": .int(h),
            "server": .string(server),
        ]
        if model.takesNegative { v["negative"] = .string(written.negative) }
        if takesFineTune(model) { v["model"] = .string(fineTune ?? "") }
        return v
    }

    // MARK: Video drafts

    /// A video draft checks the prompt, it isn't the clip: short and small. H3 makes 5 s at the least.
    public static let videoDraftSeconds = 3.0
    public static let videoDraftMaxSeconds = 5.0

    /// The video node a draft runs: Wan from a picture (image to video) or from text alone.
    public static func videoNodeType(_ model: PromptModel, start: Bool) -> String? {
        switch model {
        case .wan: start ? "RemoteWanImageToVideo" : "RemoteWanTextToVideo"
        case .ltx23: "RemoteLTX23"
        case .minimaxVideo: "RemoteH3Video"
        default: nil
        }
    }

    /// The server task of a video draft (its price and timings).
    public static func videoTask(_ model: PromptModel, start: Bool) -> String? {
        switch model {
        case .wan: start ? "wan22-i2v" : "wan22-t2v"
        case .ltx23: "ltx23-video"
        case .minimaxVideo: "h3-video"
        default: nil
        }
    }

    /// The draft's length: 3 s unless asked (at most 5); H3's 5 s, its shortest.
    public static func videoSeconds(_ model: PromptModel, asked: Double?) -> Double {
        if model == .minimaxVideo { return MovieH3.minSeconds }
        return min(max(asked ?? videoDraftSeconds, 1), videoDraftMaxSeconds)
    }

    /// The draft's frame size (H3: 544p, sized by the server; the numbers here are for the estimate).
    public static func videoSize(_ model: PromptModel, aspect: Aspect) -> (width: Int, height: Int) {
        if model == .minimaxVideo {
            switch aspect {
            case .landscape: return (960, 544)
            case .portrait: return (544, 960)
            case .square: return (720, 720)
            }
        }
        switch aspect {
        case .landscape: return (832, 480)
        case .portrait: return (480, 832)
        case .square: return (640, 640)
        }
    }

    /// Frames for the estimate and Wan's `length`: Wan at 16 fps (4k + 1), LTX at 24 fps (8k + 1), H3 at 24 fps.
    public static func videoFrames(_ model: PromptModel, seconds: Double) -> Int {
        switch model {
        case .wan: MovieShots.frames(for: seconds)
        case .ltx23: max(9, Int(((seconds * 24 - 1) / 8).rounded()) * 8 + 1)
        default: Int((seconds * MovieH3.fps).rounded(.up))
        }
    }

    /// One video draft's graph: an optional Load Image (`start`) into the model's Cloud node (with `loras` LoRA
    /// nodes), into a Preview Video. Slots: prompt, negative (Wan, LTX), seed, server, model (fine-tune), the size
    /// and length the node takes, `start`, and the LoRAs.
    /// `fast`: the mode of the models in `fastVideoModels` (Fast, or Quality for a final render).
    /// `fastest`: with `fast`, MiniMax H3's Fastest mode (AnyFlow 2.0, 4 steps); other models ignore it.
    public static func videoTemplate(_ model: PromptModel, start: Bool, loras: Int = 0, fast: Bool = true,
                                     fastest: Bool = false) -> MovieTemplate? {
        guard let type = videoNodeType(model, start: start) else { return nil }
        var inputs: [String: NodeInput] = [
            "prompt": .value(.string("")), "seed": .value(.int(0)), "server": .value(.string("")),
            "model": .value(.string("")), "fast": .value(.bool(fastVideoModels.contains(model) ? fast : true)),
        ]
        var names = ["prompt", "seed", "server", "model"]
        if model == .minimaxVideo, fast, fastest { inputs["fastest"] = .value(.bool(true)) }
        switch model {
        case .wan:
            for (k, v) in [("negative", JSONValue.string("")), ("width", .int(832)), ("height", .int(480)), ("length", .int(49))] {
                inputs[k] = .value(v)
                names.append(k)
            }
        case .ltx23:
            for (k, v) in [("negative", JSONValue.string("")), ("width", .int(832)), ("height", .int(480)), ("seconds", .double(3))] {
                inputs[k] = .value(v)
                names.append(k)
            }
        default:
            for (k, v) in [("seconds", JSONValue.double(5)), ("size", .string("544p")), ("aspect", .string("16:9"))] {
                inputs[k] = .value(v)
                names.append(k)
            }
        }
        var slots = Dictionary(uniqueKeysWithValues: names.map { ($0, MovieTemplate.Slot(node: "video", input: $0)) })
        var nodes = loraChain(loras, into: &inputs, slots: &slots)
        if start {
            nodes.append(GraphNode(id: "start", type: "LoadImage", inputs: ["path": .value(.string(""))],
                                   position: GraphPoint(x: 40, y: 300)))
            inputs["image"] = .link(node: "start", output: "image")
            slots["start"] = .init(node: "start", input: "path")
        }
        nodes += [
            GraphNode(id: "video", type: type, inputs: inputs, position: GraphPoint(x: 340, y: 40)),
            GraphNode(id: "out", type: "PreviewVideo", inputs: ["video": .link(node: "video", output: "video")],
                      position: GraphPoint(x: 720, y: 60)),
        ]
        return MovieTemplate(name: "Prompt video draft", graph: Graph(nodes: nodes), slots: slots)
    }

    /// The values for one video draft of `written` (`start`: the picture's absolute path, nil for none).
    public static func videoValues(_ written: WrittenPrompt, model: PromptModel, seed: Int, aspect: Aspect, seconds: Double,
                                   server: String, fineTune: String?, start: String?) -> [String: JSONValue] {
        var v: [String: JSONValue] = [
            "prompt": .string(written.prompt), "seed": .int(seed), "server": .string(server),
            "model": .string(fineTune ?? ""),
        ]
        let (w, h) = videoSize(model, aspect: aspect)
        switch model {
        case .wan:
            v["negative"] = .string(written.negative)
            v["width"] = .int(w)
            v["height"] = .int(h)
            v["length"] = .int(videoFrames(model, seconds: seconds))
        case .ltx23:
            v["negative"] = .string(written.negative)
            v["width"] = .int(w)
            v["height"] = .int(h)
            v["seconds"] = .double(seconds)
        default:
            v["seconds"] = .double(seconds)
            v["size"] = .string("544p")
            let ratio = switch aspect {
            case .landscape: "16:9"
            case .portrait: "9:16"
            case .square: "1:1"
            }
            v["aspect"] = .string(ratio)
        }
        if let start { v["start"] = .string(start) }
        return v
    }
}
