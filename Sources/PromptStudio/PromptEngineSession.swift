import Agent
import AIStudioLibrary
import CharacterCore
import Foundation
import LLMClient
import MovieCore

/// One prompt-engine run, headless: the agent loop with the prompt tools on the engine's vision LLM, from an idea to
/// a checked draft. Each draft waits on a cost sheet (`app.promptEngineGate`, or `gate` for a host that shows its own).
@MainActor @Observable
package final class PromptEngineSession: PromptToolHost {
    package weak var app: PromptsModel?
    package let record = PromptEngineRecord()
    let idea: String
    let video: Bool
    package let fixedModel: PromptModel?
    package let characterID: UUID?
    let llm: LLMKey
    /// Every draft's shape (a node's aspect), nil: the agent picks.
    package var aspect: PromptPreview.Aspect?
    /// Presses Run on every cost sheet (the harness, after the user approved the run).
    package var autoRun = false
    /// A scripted model instead of the LLM (the fake-server smoke test).
    package var clientOverride: (any ChatStreaming)?
    /// The cost sheet waiting for the user, when the host shows it itself (`showsOwnGate`: the Prompt Builder's
    /// Engine pane, in its own window or sheet); otherwise it goes to `app.promptEngineGate` (the main window).
    var gate: CostGate?
    var showsOwnGate = false
    /// The step titles, newest last ("Reading the rules for sdxl").
    package private(set) var steps: [String] = []
    /// The model's last words (its one-line summary after `finish`).
    package private(set) var reply = ""
    package private(set) var running = false
    package private(set) var error: String?
    private var task: Task<Void, Never>?

    package init(app: PromptsModel, idea: String, video: Bool = false, fixedModel: PromptModel? = nil, characterID: UUID? = nil,
         llm: LLMKey) {
        self.app = app
        self.idea = idea
        self.video = video
        self.fixedModel = fixedModel
        self.characterID = characterID
        self.llm = llm
    }

    var character: String? { characterID.flatMap { app?.character($0)?.name } }

    package func start() {
        guard task == nil else { return }
        task = Task { await run() }
    }

    package func stop() {
        task?.cancel()
        gate = nil
        if app?.promptEngineGate != nil { app?.promptEngineGate = nil }
    }

    /// Waits for the run to end (the harness).
    package func wait() async { await task?.value }

    package func approve(_ estimate: CostEstimate) async throws -> Bool {
        if autoRun { return true }
        guard let app else { return false }
        final class Pressed { var run = false }
        let pressed = Pressed()
        let g = CostGate(estimate: estimate, run: { pressed.run = true })
        let own = showsOwnGate
        if own { gate = g } else { app.promptEngineGate = g }
        func waiting() -> Bool { own ? gate != nil : app.promptEngineGate != nil }
        do {
            while waiting() { try await Task.sleep(for: .milliseconds(200)) }
        } catch {
            if own { gate = nil } else { app.promptEngineGate = nil }
            throw error
        }
        return pressed.run
    }

    private func run() async {
        running = true
        defer { running = false; task = nil }
        guard let app else { return }
        var config = AgentConfig(model: llm.modelID, tools: PromptTools.tools(self), mode: .acceptEdits)
        config.logLabel = "prompt-engine"
        config.maxSteps = 40
        let chat: any ChatStreaming
        var upload: (@Sendable (URL) async throws -> String)?
        if let scripted = clientOverride {
            chat = scripted
            config.vision = true
        } else {
            await app.host.refreshLLM(llm.serverID)
            guard let client = app.host.llmClient(llm.serverID), let m = app.host.llmModel(llm) else {
                error = "The prompt engine's language model isn't installed."
                return
            }
            chat = client.chat
            config.vision = m.vision == true
            if config.vision, m.engine != "llamacpp" { upload = { url in try await client.uploadMedia(url) } }
            config.inlineThinking = m.reasoningParser == nil
            config.contextLimit = m.context
            if (m.efforts ?? []).contains("on") { config.reasoningEffort = "on" }
        }
        var user = "The idea: \(idea)"
        if let fixedModel { user += "\nThe model is fixed: \(fixedModel.rawValue)." }
        if let character { user += "\nDraw \(character) (their face reference and LoRAs come with every draft)." }
        if let aspect { user += "\nEvery draft is \(aspect.rawValue)." }
        let messages: [ChatMessage] = [
            .system(PromptEngine.systemPrompt(video: video, fixed: fixedModel, character: character)), .user(user),
        ]
        record.status = "Starting the language model…"
        let ctx = ToolContext(root: app.library.root)
        ctx.uploadVideo = upload  // clip drafts are watched whole
        let record = self.record
        do {
            let outcome = try await AgentLoop.run(client: chat, messages: messages, config: config, context: ctx,
                                                  ask: { _ in .deny }, events: { [weak self] e in
                await MainActor.run {
                    guard let self else { return }
                    switch e {
                    case .toolStarted(_, let preview):
                        self.steps.append(preview.title)
                        if !preview.title.hasPrefix("Drafting") { record.status = preview.title + "…" }
                    case .assistantFinished(let content, _, _):
                        let t = content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { self.reply = t }
                    case .delta(.stats(let s)):
                        record.llmUSD += s.costUSD ?? 0
                    case .delta(.status(let st)):
                        record.status = "Language model: \(st.phase ?? st.state)"
                    default: break
                    }
                }
            })
            if record.result == nil {
                record.finish(best: nil, notes: outcome == .stepLimit ? "Stopped at the step limit." : reply)
            }
            record.status = "Done"
        } catch is CancellationError {
            if record.result == nil { record.finish(best: nil, notes: "Stopped.") }
            record.status = "Stopped"
        } catch {
            self.error = error.localizedDescription
            if record.result == nil { record.finish(best: nil, notes: "Failed: \(error.localizedDescription)") }
            record.status = "Failed"
        }
    }
}

extension PromptsModel {
    package static let promptEngineLLMKey = "promptEngineLLM"

    /// The engine's LLM: the one picked last (if still installed and with vision), else the uncensored Qwen4, else
    /// the first installed vision model (PromptEngineLLM).
    package var defaultPromptEngineLLM: LLMKey? {
        let vision = host.llmListings.flatMap { server, listing in
            listing.models.filter { $0.installed == true && $0.vision == true }.map { LLMKey(serverID: server, modelID: $0.id) }
        }
        let keys = vision.map { "\($0.serverID)/\($0.modelID)" }
        let pick = PromptEngineLLM.pick(installed: keys,
                                        saved: AppDefaults.shared.string(forKey: Self.promptEngineLLMKey))
        return pick.flatMap { p in vision.first { "\($0.serverID)/\($0.modelID)" == p } }
    }

    package func setPromptEngineLLM(_ key: LLMKey) {
        guard persistSettings else { return }
        AppDefaults.shared.set("\(key.serverID)/\(key.modelID)", forKey: Self.promptEngineLLMKey)
    }
}
