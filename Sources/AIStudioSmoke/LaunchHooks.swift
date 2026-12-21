import AIStudioAppCore
import AppKit

extension SmokeTest {
    /// Starts the smoke run the launch arguments ask for (`--smoke-…`, `--perf-chats`); each ends the app with
    /// its own exit code. Called by the shell at did-finish-launching (`AIStudioShell.launchHooks`).
    @MainActor package static func startLaunchHooks() {
        if CommandLine.arguments.contains("--smoke-tokens") { exit(SmokeTest.runTokens() ? 0 : 1) }
        if CommandLine.arguments.contains("--tool-budget") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = SmokeTest.runToolBudget(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-gpu") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runGPU(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-graph-helper") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runGraphHelper(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-claude-real") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runClaudeReal(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        } else if CommandLine.arguments.contains("--smoke-claude") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runClaude(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-local-llm") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runLocalLLM(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-mac-copy") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runMacCopy(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let gguf = SmokeTest.argument("--smoke-local-real") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runLocalReal(AIStudioShell.model!, gguf: gguf)
                exit(ok ? 0 : 1)
            }
        }
        if let gguf = SmokeTest.argument("--smoke-parity-real") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runParityReal(AIStudioShell.model!, gguf: gguf)
                exit(ok ? 0 : 1)
            }
        }
        if let agents = SmokeTest.argument("--eval-agents") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runAgentEval(AIStudioShell.model!, agents: agents)
                exit(ok ? 0 : 1)
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--eval-compare") {
            Task { @MainActor in
                let args = CommandLine.arguments
                let ok = i + 2 < args.count && SmokeTest.runEvalCompare(args[i + 1], args[i + 2])
                if i + 2 >= args.count { print("[eval] FAIL: --eval-compare needs two JSON files"); fflush(stdout) }
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-agent") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runAgent(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-sessions") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runSessions(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-flow") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runFlow(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-code-graph") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runCodeGraph(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-git") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runGit(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-ui") {
            Task { @MainActor in
                let ok = await SmokeTest.runUI()
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-ui-self") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runUISelf(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-explorer") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runExplorer(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--perf-chats") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runPerfChats(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-chat") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runChat(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-studio-agent") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runStudioAgent(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-movie") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runMovie(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-characters") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runCharacters(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let id = SmokeTest.argument("--smoke-characters-real") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runCharactersReal(AIStudioShell.model!, modelID: id)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-remote") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runRemote(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-sound") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runSound(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-speech") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runSpeech(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-music") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runMusic(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-video") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runVideo(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-wan") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runWan(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let link = SmokeTest.argument("--smoke-wan-lora") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runWanLoRA(AIStudioShell.model!, link: link)
                exit(ok ? 0 : 1)
            }
        }
        if let message = SmokeTest.argument("--smoke-object3d-real") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runObject3DReal(AIStudioShell.model!, message: message)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-object3d-reach") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runObject3DReach(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-object3d-agent") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runObject3DAgent(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-object3d") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runObject3D(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-metalgraphics") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runMetalGraphics(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-welcome") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runWelcome(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-prompt-chat") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runPromptChat(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let url = SmokeTest.argument("--smoke-prompt-engine-fake") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runPromptEngineFake(AIStudioShell.model!, url: url)
                exit(ok ? 0 : 1)
            }
        }
        if let folder = SmokeTest.argument("--smoke-engine-judge") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runEngineJudge(AIStudioShell.model!, folder: folder)
                exit(ok ? 0 : 1)
            }
        }
        if let calls = SmokeTest.argument("--smoke-prompt-draft") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runPromptDraftReal(AIStudioShell.model!, calls: calls)
                exit(ok ? 0 : 1)
            }
        }
        if let idea = SmokeTest.argument("--smoke-prompt-engine-node") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runPromptEngineNodeReal(AIStudioShell.model!, idea: idea)
                exit(ok ? 0 : 1)
            }
        }
        if let idea = SmokeTest.argument("--smoke-prompt-engine") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runPromptEngineReal(AIStudioShell.model!, idea: idea)
                exit(ok ? 0 : 1)
            }
        }
        if let link = SmokeTest.argument("--smoke-library-model") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await SmokeTest.runLibraryModel(AIStudioShell.model!, link: link)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-flux") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runFlux(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-media") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runMedia(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let prompt = SmokeTest.requestedPrompt {
            Task { @MainActor in
                // Wait for SwiftUI to create the model.
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.run(AIStudioShell.model!, prompt: prompt)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-xy") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runPlot(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if let idea = SmokeTest.argument("--smoke-assist") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runAssistant(AIStudioShell.model!, idea: idea)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-workflows") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeTest.runWorkflows(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--smoke-chrome") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let ok = await SmokeChrome.run(AIStudioShell.model!)
                exit(ok ? 0 : 1)
            }
        }
    }
}
