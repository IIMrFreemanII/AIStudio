import Foundation
import GraphRuntime
import MLX
import NodesStandard

/// The app's prompt engine, for the Prompt Engine node: installed by the app at launch (nodes can't reach it
/// otherwise). Lock-protected: nodes run off the main actor.
public enum PromptEngineHooks {
    public struct Request: Sendable, Equatable {
        public var idea: String
        /// A prompt model's raw value (`PromptEngineNode.targets`).
        public var target: String
        /// A saved character's name ("" for none).
        public var character: String
        /// portrait, square or landscape.
        public var aspect: String
        public init(idea: String, target: String, character: String = "", aspect: String = "portrait") {
            self.idea = idea
            self.target = target
            self.character = character
            self.aspect = aspect
        }
    }

    public struct Result: Sendable, Equatable {
        public var prompt: String
        public var negative: String
        /// Library LoRA ids and strengths, in order.
        public var loras: [Lo]
        public var seed: Int
        /// The library fine-tune the best try used ("" = the base model).
        public var model: String
        /// The best try's picture (a video try: the picture it started from, or its first frame), an absolute path.
        public var imageFile: String
        public var passed: Bool
        public struct Lo: Sendable, Equatable {
            public var id: String
            public var strength: Double
            public init(id: String, strength: Double) { self.id = id; self.strength = strength }
        }
        public init(prompt: String, negative: String, loras: [Lo] = [], seed: Int, model: String = "", imageFile: String,
                    passed: Bool) {
            self.prompt = prompt
            self.negative = negative
            self.loras = loras
            self.seed = seed
            self.model = model
            self.imageFile = imageFile
            self.passed = passed
        }
    }

    public typealias Runner = @Sendable (Request, _ status: @escaping @Sendable (String) -> Void) async throws -> Result

    private static let lock = NSLock()
    nonisolated(unsafe) private static var runner: Runner?

    public static func install(_ run: Runner?) { lock.withLock { runner = run } }
    static var installed: Runner? { lock.withLock { runner } }
}

public enum PromptEngineNodeError: Error, LocalizedError {
    case noEngine, emptyIdea

    public var errorDescription: String? {
        switch self {
        case .noEngine: "The prompt engine runs only in the AIStudio app."
        case .emptyIdea: "Type the idea: what the picture or clip should show."
        }
    }
}

/// The prompt engine as a node: from an idea, the agent writes a prompt for the target model, drafts it on the GPU
/// server (a cost sheet before each draft), looks, fixes, and gives the passing prompt, negative, LoRAs, seed,
/// fine-tune and picture to the nodes after it. Same inputs, same result: a run reuses it until the idea or a setting changes.
public struct PromptEngineNode: NodeImplementation {
    /// The models it writes for (MovieCore's `PromptModel` raw values; the app checks they match).
    public static let targets = ["sdxl", "sdxlPony", "sdxlIllustrious", "sd35", "flux", "chroma", "anima", "qwenImage",
                                 "minimaxImage", "wan", "ltx23", "minimaxVideo"]

    public static let schema = NodeSchema(
        type: "PromptEngine", displayName: "Prompt Engine (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("idea", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("target", .string, default: .string("sdxl"), widget: .choice(targets)),
            // A saved character's name: drafts draw them with their face and LoRAs ("" for none).
            InputSpec("character", .string, default: .string(""), widget: .text()),
            InputSpec("aspect", .string, default: .string("portrait"), widget: .choice(["portrait", "square", "landscape"])),
        ],
        outputs: [OutputSpec("prompt", .string), OutputSpec("negative", .string), OutputSpec("loras", .cloudLoRAs),
                  OutputSpec("seed", .int), OutputSpec("model", .string), OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        guard let run = PromptEngineHooks.installed else { throw PromptEngineNodeError.noEngine }
        let idea = try inputs.string("idea").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty else { throw PromptEngineNodeError.emptyIdea }
        let request = PromptEngineHooks.Request(idea: idea, target: try inputs.string("target"),
                                                character: ((try? inputs.string("character")) ?? "").trimmingCharacters(in: .whitespaces),
                                                aspect: (try? inputs.string("aspect")) ?? "portrait")
        // The engine's drafts are graphs of their own: a headless run's gate is let go meanwhile, as GPU nodes do.
        let r = try await RemoteWait.outside { try await run(request) { text in context.status(text) } }
        let loras = try r.loras.map { try RemoteLoRANode.library($0.id, strength: $0.strength) }
        context.status(r.passed ? "Passed: seed \(r.seed)" : "Closest try: seed \(r.seed)")
        return ["prompt": .string(r.prompt), "negative": .string(r.negative), "loras": .object(loras),
                "seed": .int(r.seed), "model": .string(r.model), "image": .object(try loadImage(URL(fileURLWithPath: r.imageFile)))]
    }
}
