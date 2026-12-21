// swift-tools-version: 6.0
import Foundation
import PackageDescription

/// MetalGraphics, the UI library the app is moving to (docs/metalgraphics-migration-plan.md): its checkout beside this
/// repository while developing. Found by walking up from here, so a worktree inside this repo (`.claude/worktrees/…`)
/// finds the same `../MetalGraphics`; `METALGRAPHICS_PATH` overrides it.
func metalGraphicsPath() -> String {
    if let path = ProcessInfo.processInfo.environment["METALGRAPHICS_PATH"], !path.isEmpty { return path }
    var folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    while folder.path != "/" {
        let library = folder.deletingLastPathComponent().appendingPathComponent("MetalGraphics")
        if FileManager.default.fileExists(atPath: library.appendingPathComponent("Package.swift").path) { return library.path }
        folder = folder.deletingLastPathComponent()
    }
    return "../MetalGraphics"
}
func mg(_ product: String) -> Target.Dependency { .product(name: product, package: "MetalGraphics") }

let package = Package(
    name: "AIStudio",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "MLXDiffusionCore", targets: ["MLXDiffusionCore"]),
        .library(name: "QwenImage21", targets: ["QwenImage21"]),
        .library(name: "LTX2", targets: ["LTX2"]),
        .library(name: "StableAudio", targets: ["StableAudio"]),
        .library(name: "ACEStep", targets: ["ACEStep"]),
        .library(name: "KokoroSpeech", targets: ["KokoroSpeech"]),
        .library(name: "Wan", targets: ["Wan"]),
        .library(name: "Flux", targets: ["Flux"]),
        .library(name: "GraphRuntime", targets: ["GraphRuntime"]),
        .library(name: "NodesStandard", targets: ["NodesStandard"]),
        .library(name: "AIStudioProtocol", targets: ["AIStudioProtocol"]),
        .library(name: "NodesRemote", targets: ["NodesRemote"]),
        .library(name: "LLMClient", targets: ["LLMClient"]),
        .library(name: "Agent", targets: ["Agent"]),
        .library(name: "MovieCore", targets: ["MovieCore"]),
        .library(name: "CharacterCore", targets: ["CharacterCore"]),
        .library(name: "AIStudioServer", targets: ["AIStudioServer"]),
        .library(name: "Render3D", targets: ["Render3D"]),
        .library(name: "Retopo", targets: ["Retopo"]),
        .library(name: "RetopoIO", targets: ["RetopoIO"]),
        .library(name: "RetopoBench", targets: ["RetopoBench"]),
        .executable(name: "retopo-bench", targets: ["retopo-bench"]),
        .executable(name: "ltx-probe-text", targets: ["ltx-probe-text"]),
        .executable(name: "ltx-probe-dit", targets: ["ltx-probe-dit"]),
        .executable(name: "ltx-probe-vae", targets: ["ltx-probe-vae"]),
        .executable(name: "ltx-probe-audio", targets: ["ltx-probe-audio"]),
        .executable(name: "ace-probe-text", targets: ["ace-probe-text"]),
        .executable(name: "ace-probe-dit", targets: ["ace-probe-dit"]),
        .executable(name: "ace-probe-lm", targets: ["ace-probe-lm"]),
        .executable(name: "ace-probe-vae", targets: ["ace-probe-vae"]),
        .executable(name: "kokoro-probe-g2p", targets: ["kokoro-probe-g2p"]),
        .executable(name: "kokoro-probe-model", targets: ["kokoro-probe-model"]),
        .executable(name: "wan-probe", targets: ["wan-probe"]),
        .executable(name: "flux-probe", targets: ["flux-probe"]),
        .executable(name: "aistudio-cli", targets: ["aistudio-cli"]),
        .executable(name: "AIStudioApp", targets: ["AIStudioApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift.git", .upToNextMinor(from: "0.33.0")),
        .package(url: "https://github.com/huggingface/swift-transformers.git", .upToNextMinor(from: "1.4.0")),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
        // The remote server (`aistudio-cli serve`) only; the app talks to it with URLSession.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.28.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.8.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.3.0"),
        // The coding chat's terminal (a terminal emulator on a pseudo-terminal). 1.19 is the last release before the
        // 2.0 I/O rework (the 1.99 previews).
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", .upToNextMinor(from: "1.19.0")),
        // Syntax highlighting (CodeEditing): tree-sitter and its grammars, pinned exactly. swift-tree-sitter has a stray
        // 0.25.0 tag that sorts above 0.10.0, so never use `from:` for it.
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", exact: "0.10.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter", exact: "0.25.10"),
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.4-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", exact: "0.24.8"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-bash", exact: "0.25.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-html", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-toml", exact: "0.7.0"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown", exact: "0.5.4"),
        // python, javascript, css and yaml, vendored: see Packages/TreeSitterGrammars/Package.swift for why.
        .package(path: "Packages/TreeSitterGrammars"),
        .package(name: "MetalGraphics", path: metalGraphicsPath()),
    ],
    targets: [
        .target(
            name: "MLXDiffusionCore",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        .target(
            name: "QwenImage21",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .target(
            name: "LTX2Text",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // Development probe: runs LTX2Text on dumped reference inputs and reports the error.
        .executableTarget(
            name: "ltx-probe-text",
            dependencies: ["LTX2Text", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "LTX2Transformer",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        // Development probe: runs LTX2Transformer on dumped reference inputs and reports the error.
        .executableTarget(
            name: "ltx-probe-dit",
            dependencies: ["LTX2Transformer", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "LTX2VAE",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        // Development probe: runs LTX2VAE on dumped reference inputs and reports the error.
        .executableTarget(
            name: "ltx-probe-vae",
            dependencies: ["LTX2VAE", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "LTX2Audio",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        // Development probe: runs LTX2Audio on dumped reference inputs and reports the error.
        .executableTarget(
            name: "ltx-probe-audio",
            dependencies: ["LTX2Audio", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        // LTX-2.3: text/image-to-video with a synchronized soundtrack (distilled two-stage pipeline).
        .target(
            name: "LTX2",
            dependencies: [
                "MLXDiffusionCore", "LTX2Text", "LTX2Transformer", "LTX2VAE", "LTX2Audio",
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        // Stable Audio Open Small: text-to-sound (T5 + DiT + Oobleck VAE).
        .target(
            name: "StableAudio",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // ACE-Step 1.5 (music): Qwen3 encoders and the condition encoder.
        .target(
            name: "ACEStepText",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // Development probe: runs ACEStepText on dumped reference inputs and reports the error.
        .executableTarget(
            name: "ace-probe-text",
            dependencies: ["ACEStepText", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift"),
                           .product(name: "Tokenizers", package: "swift-transformers")]
        ),
        // ACE-Step 1.5: the diffusion transformer and its sampler.
        .target(
            name: "ACEStepDiT",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        .executableTarget(
            name: "ace-probe-dit",
            dependencies: ["ACEStepDiT", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        // ACE-Step 1.5: the 5 Hz planner LM (song blueprint and audio codes).
        .target(
            name: "ACEStepLM",
            dependencies: [
                "ACEStepText",
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .executableTarget(
            name: "ace-probe-lm",
            dependencies: ["ACEStepLM", "ACEStepText", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift"),
                           .product(name: "Tokenizers", package: "swift-transformers")]
        ),
        .executableTarget(
            name: "ace-probe-vae",
            dependencies: ["StableAudio", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        // ACE-Step 1.5: text/lyrics-to-music pipeline (planner → DiT → Oobleck VAE at 48 kHz).
        .target(
            name: "ACEStep",
            dependencies: [
                "MLXDiffusionCore", "ACEStepText", "ACEStepDiT", "ACEStepLM", "StableAudio",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // Kokoro-82M (speech): pure-Swift English G2P (misaki lexicons, no espeak) …
        .target(
            name: "KokoroG2P",
            resources: [.copy("Lexicons")]
        ),
        .executableTarget(name: "kokoro-probe-g2p", dependencies: ["KokoroG2P"]),
        // … and the StyleTTS2/iSTFTNet model with the speech pipeline.
        .target(
            name: "Kokoro",
            dependencies: [
                "MLXDiffusionCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        .target(
            name: "KokoroSpeech",
            dependencies: ["Kokoro", "KokoroG2P", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .executableTarget(
            name: "kokoro-probe-model",
            dependencies: ["Kokoro", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        // T5 v1.1 / umT5 XXL text encoder (Wan's umT5, Flux's T5).
        .target(
            name: "T5Text",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        // Wan 2.2 A14B (video): the 14B DiT experts, the Wan 2.1 VAE and the pipeline.
        .target(
            name: "WanTransformer",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "WanVAE",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "Wan",
            dependencies: [
                "MLXDiffusionCore", "T5Text", "WanTransformer", "WanVAE",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "Hub", package: "swift-transformers"),
            ]
        ),
        // Development probe: runs the Wan modules on dumped reference inputs and reports the error.
        .executableTarget(
            name: "wan-probe",
            dependencies: ["Wan", "T5Text", "WanTransformer", "WanVAE", "MLXDiffusionCore",
                           .product(name: "MLX", package: "mlx-swift")]
        ),
        // FLUX.1 [dev] (images): the CLIP-L text encoder, the MMDiT transformer, the 16-channel VAE and the pipeline.
        .target(
            name: "CLIPText",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "FluxTransformer",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "FluxVAE",
            dependencies: ["MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .target(
            name: "Flux",
            dependencies: [
                "MLXDiffusionCore", "T5Text", "CLIPText", "FluxTransformer", "FluxVAE",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // Development probe: runs the Flux modules on dumped reference inputs and reports the error.
        .executableTarget(
            name: "flux-probe",
            dependencies: ["Flux", "CLIPText", "FluxTransformer", "FluxVAE", "T5Text", "MLXDiffusionCore",
                           .product(name: "MLX", package: "mlx-swift"),
                           .product(name: "Tokenizers", package: "swift-transformers")]
        ),
        .target(name: "GraphRuntime"),
        .target(
            name: "AIStudioLibrary",
            dependencies: ["GraphRuntime", "Retopo"],
            resources: [.copy("Presets")]
        ),
        // AIStudio's part of the app graph (MetalGraphics' AppGraph): the nodes and links of the workflows, results,
        // chats and studios' documents, made from plain snapshots the app's providers read (Foundation only).
        .target(
            name: "AIStudioGraph",
            dependencies: [mg("AppGraph")]
        ),
        // AIStudio's smoke suite for MetalGraphics' runner (`InProcessSmoke` in `AIStudioAppTests`): checks by command
        // and by label, with nothing of the app's own.
        .target(
            name: "AIStudioSmokeChecks",
            dependencies: [mg("MetalGraphicsSmoke")]
        ),
        .target(
            name: "NodesStandard",
            dependencies: [
                "GraphRuntime",
                "MLXDiffusionCore",
                "QwenImage21",
                "LTX2",
                "StableAudio",
                "ACEStep",
                "KokoroSpeech",
                "Wan",
                "Flux",
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        // Nodes that run models on a GPU server (server/gpu, on Modal or a GPU box) and return local values.
        .target(
            name: "NodesRemote",
            dependencies: [
                "GraphRuntime", "MLXDiffusionCore", "NodesStandard", "AIStudioProtocol",
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        // Wire format shared by the remote server, the app and the tests (no MLX, no networking stack).
        .target(
            name: "AIStudioProtocol",
            dependencies: ["GraphRuntime"]
        ),
        // Chats with LLMs on a GPU server: OpenAI-compatible streaming (SSE), the server's /v1/llm routes, transcripts.
        .target(
            name: "LLMClient",
            dependencies: ["AIStudioProtocol"]
        ),
        // The coding agent: tools that read, search, edit and run things in a project on this Mac, permission modes,
        // and the loop that drives a model's tool calls.
        .target(
            name: "Agent",
            dependencies: ["LLMClient", "AIStudioLibrary"]
        ),
        // Claude on the user's subscription: the installed `claude` CLI run headless, our tools served to it over MCP,
        // streamed back as ChatEvents so the agent loop and every feature use it like any chat model.
        .target(
            name: "ClaudeEngine",
            dependencies: ["LLMClient"]
        ),
        // Movies: script, cast and shots, the LLM planner, render templates and cost estimates (no UI).
        .target(
            name: "MovieCore",
            dependencies: ["GraphRuntime", "LLMClient", "Agent"]
        ),
        // Character chat: companion characters, memory, prompts, media tags and storage (no UI).
        .target(
            name: "CharacterCore",
            dependencies: ["MovieCore", "LLMClient", "Agent", "GraphRuntime"],
            // The prompt engine's rule book: a copy of docs/prompting.md (PromptEngineTests checks they match).
            resources: [.copy("Resources/prompting.md")]
        ),
        // Drives other Mac apps for the coding agent's UI testing: accessibility, CGEvent, ScreenCaptureKit, AVFoundation.
        .target(
            name: "UIControl",
            dependencies: ["Agent"],
            linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("ApplicationServices"),
                             .linkedFramework("AVFoundation"), .linkedFramework("CoreMedia"),
                             .linkedFramework("AppKit"), .linkedFramework("CoreGraphics")]
        ),
        // `aistudio-cli serve`: runs graphs for remote clients, plus the web dashboard.
        .target(
            name: "AIStudioServer",
            dependencies: [
                "GraphRuntime",
                "NodesStandard",
                "MLXDiffusionCore",
                "AIStudioProtocol",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            resources: [.copy("Resources/dashboard")],
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .executableTarget(
            name: "aistudio-cli",
            dependencies: [
                "MLXDiffusionCore",
                "LTX2",
                "StableAudio",
                "ACEStep",
                "KokoroSpeech",
                "Wan",
                "Flux",
                "FluxVAE",
                "QwenImage21",
                "GraphRuntime",
                "NodesStandard",
                "NodesRemote",
                "AIStudioProtocol",
                "AIStudioServer",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        // Tree-sitter syntax highlighting: a grammar registry and a highlighter that returns coloured spans.
        .target(
            name: "CodeEditing",
            dependencies: [
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "SwiftTreeSitterLayer", package: "swift-tree-sitter"),
                .product(name: "TreeSitter", package: "tree-sitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterPython", package: "TreeSitterGrammars"),
                .product(name: "TreeSitterJavaScript", package: "TreeSitterGrammars"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
                .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
                .product(name: "TreeSitterC", package: "tree-sitter-c"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterHTML", package: "tree-sitter-html"),
                .product(name: "TreeSitterCSS", package: "TreeSitterGrammars"),
                .product(name: "TreeSitterYAML", package: "TreeSitterGrammars"),
                .product(name: "TreeSitterTOML", package: "tree-sitter-toml"),
                .product(name: "TreeSitterMarkdown", package: "tree-sitter-markdown"),
            ]
        ),
        // The app's design system (MG): tokens, theme and typeface, controls, menus, floating surfaces, sheets.
        .target(
            name: "MGDesign",
            dependencies: ["AIStudioLibrary"],
            resources: [.copy("Resources/Fonts")]   // JetBrains Mono (OFL)
        ),
        // The app's surfaces drawn by MetalGraphics instead of SwiftUI, and the thread-safe stores they read
        // (docs/metalgraphics-migration-plan.md). It never imports SwiftUI: the two UIs share names (Text, Button…).
        .target(
            name: "MGSurfaces",
            dependencies: ["GraphRuntime", mg("MetalGraphicsLib"), mg("ReactiveUI")],
            swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances")]
        ),
        // The chats' surfaces drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5): Sessions, the
        // language models, the chat itself and the coding panes, with their thread-safe stores. Like MGSurfaces it
        // imports no SwiftUI and no feature module; the app's bridges keep it in step with ChatKit.
        .target(
            name: "MGChat",
            dependencies: ["MGSurfaces", mg("MetalGraphicsLib"), mg("ReactiveUI")],
            swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances")]
        ),
        // The studios' surfaces drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5): Characters and
        // Movies now; 3D Objects, the Prompt Builder and the Studio agent's panel later. Like MGChat it imports no SwiftUI
        // and no feature module; the app's bridges keep it in step with the feature models.
        .target(
            name: "MGStudios",
            dependencies: ["MGChat", "MGSurfaces", "Agent", mg("MetalGraphicsLib"), mg("ReactiveUI")],
            swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances")]
        ),
        // What the app's 3D viewers show models with, no UI: the live model cache, the camera handle, view modes and
        // lighting, markers, stills, turntables and posters (the viewers are MetalGraphics viewports, Viewer3DBridge).
        .target(
            name: "Viewer3D",
            dependencies: ["AIStudioLibrary", "Render3D", "Retopo"]
        ),
        // The 3D objects feature (documents, retopology, cloud jobs) behind Objects3DHost, which the app implements; its
        // panel and workspace are MGStudios'.
        .target(
            name: "Objects3D",
            dependencies: ["Viewer3D", "MovieCore", "AIStudioLibrary", "GraphRuntime", "MLXDiffusionCore",
                           "NodesRemote", "Render3D", "Retopo", "RetopoIO"]
        ),
        // The characters feature (gallery, editor, creator, portraits, voice samples, LoRA training) behind
        // CharactersHost, which the app implements. Character chats stay in the app.
        .target(
            name: "Characters",
            dependencies: ["CharacterCore", "MovieCore", "AIStudioLibrary", "LLMClient",
                           "NodesRemote", "NodesStandard"],
            // The creator's option example photos (made with OptionImageMaker).
            resources: [.copy("Resources/OptionImages")]
        ),
        // Movie Studio: the open movies and every stage from the idea to the export, without UI (the pages are MGStudios',
        // kept in step by the app's MoviesBridge). MoviesModel is owned by the app through MoviesHost (GPU servers, graph
        // runs, the chat models that write, the viewer, 4K).
        .target(
            name: "MovieStudio",
            dependencies: ["ClaudeEngine", "MovieCore", "AIStudioLibrary", "Agent", "LLMClient", "GraphRuntime", "NodesRemote"]
        ),
        // The prompt tools: the Prompt Builder, the headless Prompt Engine (sessions, node hook, try cards) and the tools
        // prompt chats and the Studio agent share. PromptsModel is owned by the app through PromptsHost.
        .target(
            name: "PromptStudio",
            dependencies: ["Characters", "CharacterCore", "MovieCore", "MovieStudio", "AIStudioLibrary", "Agent",
                           "LLMClient", "GraphRuntime", "NodesRemote", "NodesStandard"]
        ),
        // Chats: the chat documents, the send loop and agent runs, the chat models (LLMCatalog), the chat UI (transcript,
        // tool cards, composer, sessions list). ChatsModel is owned by the app through ChatsHost; each kind of chat a
        // feature answers gets its reply from a handler the app registers.
        .target(
            name: "ChatKit",
            dependencies: ["Viewer3D", "Characters", "CharacterCore", "PromptStudio", "MovieCore", "Agent",
                           "LLMClient", "ClaudeEngine", "AIStudioLibrary", "AIStudioProtocol", "GraphRuntime", "NodesRemote", "NodesStandard",
                           "UIControl", "CodeEditing", mg("MetalGraphicsCore"),
                           .product(name: "SwiftTerm", package: "SwiftTerm")],
            linkerSettings: [.linkedFramework("AVKit"), .linkedFramework("AVFoundation"), .linkedFramework("WebKit"),
                             .linkedFramework("PDFKit"), .linkedFramework("QuickLookUI")]
        ),
        // Character chats: replies in character, group turns, check-ins, memory passes, and the photos, voice and
        // video messages replies ask for. Above ChatKit and Characters (both sit under the prompt tools and chats).
        .target(
            name: "CharacterChats",
            dependencies: ["ChatKit", "Characters", "CharacterCore", "AIStudioLibrary", "MovieCore", "Agent", "LLMClient", "NodesRemote"]
        ),
        // A 3D object's agent chat: its tools and its reply (the workspace is MGStudios'). Above
        // Objects3D and ChatKit, so Objects3D doesn't rebuild when ChatKit's interface changes.
        .target(
            name: "Object3DChats",
            dependencies: ["Objects3D", "ChatKit", "Viewer3D", "Render3D", "Retopo", "RetopoIO", "PromptStudio", "Agent",
                           "LLMClient", "MLXDiffusionCore", "MovieCore", "AIStudioLibrary"]
        ),
        // The app itself, as a library so the smoke tests can sit beside it (the folder keeps its name).
        .target(
            name: "AIStudioAppCore",
            dependencies: [
                "MGDesign",
                "ClaudeEngine",
                "ChatKit",
                "CharacterChats",
                "Object3DChats",
                "Viewer3D",
                "Objects3D",
                "Characters",
                "MovieStudio",
                "PromptStudio",
                "MLXDiffusionCore",
                "GraphRuntime",
                "NodesStandard",
                "NodesRemote",
                "AIStudioLibrary",
                "AIStudioProtocol",
                "ModelImport",
                "LLMClient",
                "Agent",
                "MovieCore",
                "CharacterCore",
                "CodeEditing",
                "MGSurfaces",
                "MGChat",
                "Render3DViewport",
                "MGStudios",
                "AIStudioGraph",
                mg("AppGraph"),
                mg("MetalGraphicsLib"),
                mg("MetalGraphicsAutomation"),
                mg("MetalGraphicsAgent"),
                mg("MetalGraphicsAgentUI"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/AIStudioApp",
            // AVKit's SwiftUI VideoPlayer (and the chat's PDF and Quick Look previews) need their frameworks linked
            // explicitly in a SwiftPM build.
            linkerSettings: [.linkedFramework("AVKit"), .linkedFramework("AVFoundation"), .linkedFramework("WebKit"),
                             .linkedFramework("PDFKit"), .linkedFramework("QuickLookUI")]
        ),
        // The Studio agent (floating panel, architect and workers, the tools that drive the app), above the app: it
        // reaches into every feature and shows the chat views, so the app holds it only as a `StudioAgentPort`, made
        // by the factory `main.swift` sets.
        .target(
            name: "StudioAgent",
            dependencies: ["ClaudeEngine", "AIStudioAppCore", "ChatKit", "Agent", "LLMClient", "MovieCore", "MovieStudio",
                           "Objects3D", "Object3DChats", "CharacterCore", "AIStudioLibrary", "GraphRuntime", "NodesRemote", "PromptStudio",
                           "MGChat", "MGStudios", "MGSurfaces", mg("MetalGraphicsLib"), mg("MetalGraphicsAutomation"), mg("ReactiveUI")]
        ),
        // The `--smoke-…` and `--perf-chats` runs: they drive AppModel like the UI does, from outside the app module,
        // so editing a smoke test rebuilds only this module.
        .target(
            name: "AIStudioSmoke",
            dependencies: [
                "AIStudioAppCore", "AIStudioGraph", "ChatKit", "CharacterChats", "Object3DChats", "StudioAgent", "PromptStudio", "MGDesign", "Viewer3D", "Objects3D", "Characters", "MovieStudio", "LLMClient", "ClaudeEngine", "Agent", "MovieCore", "AIStudioLibrary", "NodesRemote",
                "GraphRuntime", "CharacterCore", "MLXDiffusionCore", "NodesStandard", "Render3D", "UIControl",
                "Retopo", "RetopoIO", "CodeEditing", "MGSurfaces", "MGChat", "MGStudios", mg("MetalGraphicsAutomation"),
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        // The executable: hands the smoke runs to the app delegate and starts the app.
        .executableTarget(
            name: "AIStudioApp",
            dependencies: ["AIStudioAppCore", "StudioAgent", "AIStudioSmoke"],
            path: "Sources/AIStudioAppMain"
        ),
        .testTarget(
            name: "CodeEditingTests",
            dependencies: ["CodeEditing"]
        ),
        .testTarget(
            name: "AIStudioGraphTests",
            dependencies: ["AIStudioGraph", mg("AppGraph")]
        ),
        // The app itself in the test process, headless (`AIStudioShell.automation`): the smoke suite in memory.
        .testTarget(
            name: "AIStudioAppTests",
            dependencies: ["AIStudioAppCore", "StudioAgent", "AIStudioSmokeChecks", mg("MetalGraphicsSmoke"),
                           mg("MetalGraphicsSmokeInProcess"), mg("MetalGraphicsAutomation")]
        ),
        .testTarget(
            name: "MLXDiffusionCoreTests",
            dependencies: ["MLXDiffusionCore", "QwenImage21"]
        ),
        .testTarget(
            name: "StableAudioTests",
            dependencies: ["StableAudio", .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "KokoroG2PTests",
            dependencies: ["KokoroG2P"]
        ),
        .testTarget(
            name: "KokoroSpeechTests",
            dependencies: ["KokoroSpeech", "KokoroG2P"]
        ),
        .testTarget(
            name: "ACEStepTests",
            dependencies: ["ACEStep", .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "WanTests",
            dependencies: ["Wan", "WanTransformer", .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "FluxTests",
            dependencies: ["Flux", "FluxTransformer", "CLIPText", "MLXDiffusionCore",
                           .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "LTX2Tests",
            dependencies: ["LTX2", "MLXDiffusionCore", .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "GraphRuntimeTests",
            dependencies: ["GraphRuntime"]
        ),
        .testTarget(
            name: "NodesRemoteTests",
            dependencies: ["NodesRemote", "NodesStandard", "GraphRuntime", "MLXDiffusionCore", "AIStudioProtocol",
                           .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "AgentTests",
            dependencies: ["Agent", "LLMClient"]
        ),
        .testTarget(
            name: "MovieCoreTests",
            dependencies: ["MovieCore", "GraphRuntime", "LLMClient", "Agent"]
        ),
        .testTarget(
            name: "CharacterCoreTests",
            dependencies: ["CharacterCore", "LLMClient", "Agent", "GraphRuntime", "MovieCore"]
        ),
        // MGSurfaces headless (UIHarness: no window, synthetic input): runs under `swift test` and Tools/test.py.
        .testTarget(
            name: "MGSurfacesTests",
            dependencies: ["MGSurfaces", "GraphRuntime", mg("MetalGraphicsLib"), mg("MetalGraphicsTesting")]
        ),
        // MGChat headless (UIHarness), as MGSurfacesTests.
        .testTarget(
            name: "MGChatTests",
            dependencies: ["MGChat", "MGSurfaces", mg("MetalGraphicsLib"), mg("MetalGraphicsTesting")]
        ),
        // MGStudios headless (UIHarness), as MGChatTests.
        .testTarget(
            name: "MGStudiosTests",
            dependencies: ["MGStudios", "MGChat", "MGSurfaces", "Agent", mg("MetalGraphicsLib"), mg("MetalGraphicsTesting")]
        ),
        .testTarget(
            name: "UIControlTests",
            dependencies: ["UIControl", "Agent"]
        ),
        .testTarget(
            name: "LLMClientTests",
            dependencies: ["LLMClient", "AIStudioProtocol"]
        ),
        .testTarget(
            name: "ClaudeEngineTests",
            dependencies: ["ClaudeEngine", "LLMClient"]
        ),
        .testTarget(
            name: "AIStudioProtocolTests",
            dependencies: ["AIStudioProtocol", "GraphRuntime", "NodesStandard"]
        ),
        .testTarget(
            name: "AIStudioServerTests",
            dependencies: [
                "AIStudioServer", "AIStudioProtocol", "GraphRuntime",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ]
        ),
        .testTarget(
            name: "AIStudioLibraryTests",
            dependencies: ["AIStudioLibrary", "GraphRuntime", "NodesStandard", "NodesRemote"]
        ),
        // The Metal 4 PBR renderer: glTF/GLB loading, the GPU core and its shaders (default.metallib in the bundle).
        .target(
            name: "Render3D",
            resources: [.copy("Environments")]
        ),
        .testTarget(
            name: "Render3DTests",
            dependencies: ["Render3D"],
            resources: [.copy("Fixtures")]
        ),
        // Render3D's frame driver in a MetalGraphics RenderViewport (docs/metalgraphics-migration-plan.md, 5.8): the
        // viewer's second host beside Render3DView. Imports MetalGraphicsLib, never SwiftUI.
        .target(
            name: "Render3DViewport",
            dependencies: ["Render3D", mg("MetalGraphicsLib"), mg("MetalGraphicsRendering")]
        ),
        // The viewport host headless (HeadlessApp: no window, the window's executor on the test thread).
        .testTarget(
            name: "Render3DViewportTests",
            dependencies: ["Render3DViewport", "Render3D", mg("MetalGraphicsLib"), mg("MetalGraphicsRendering")]
        ),
        // Our own retopology tool: polygon mesh core, OBJ I/O, surface index and the benchmark quality metrics.
        // Always optimized: the remesh, unwrap and bake are 8–100× slower unoptimized, too slow for the Debug app.
        .target(name: "Retopo", swiftSettings: [.unsafeFlags(["-O"])]),
        .testTarget(name: "RetopoTests", dependencies: ["Retopo"]),
        // Loads GLBs for the retopology tool and runs the whole remesh → unwrap → bake → GLB job.
        .target(name: "RetopoIO", dependencies: ["Retopo", "Render3D"]),
        .testTarget(name: "RetopoIOTests", dependencies: ["RetopoIO", "Retopo", "Render3D"]),
        // Benchmark runner for retopology results: scores, a Markdown report and wireframe comparison sheets.
        .target(name: "RetopoBench", dependencies: ["Retopo", "RetopoIO", "Render3D"]),
        .executableTarget(
            name: "retopo-bench",
            dependencies: [
                "RetopoBench", "Retopo",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "RetopoBenchTests", dependencies: ["RetopoBench", "RetopoIO", "Retopo", "Render3D"]),
        // Converts fine-tuned transformers (Civitai single files, diffusers folders) into the local model layouts.
        .target(
            name: "ModelImport",
            dependencies: ["MLXDiffusionCore", "FluxTransformer", .product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(
            name: "ModelImportTests",
            dependencies: ["ModelImport", "Flux", "FluxTransformer", "QwenImage21", "WanTransformer", "MLXDiffusionCore",
                           .product(name: "MLX", package: "mlx-swift")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
