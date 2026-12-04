import CharacterCore
import Foundation
import LLMClient
import MovieCore
import NodesRemote

/// The Prompt Engine node's side in the app: each run is a headless `PromptEngineSession` on the engine's language
/// model, with the node's model fixed, its drafts' cost sheets in the main window (`promptEngineGate`).
extension PromptsModel {
    package func installPromptEngineHook() {
        PromptEngineHooks.install { [weak self] request, status in
            guard let self else { throw PromptEngineNodeError.noEngine }
            return try await self.runPromptEngineNode(request, status: status)
        }
    }

    package func runPromptEngineNode(_ request: PromptEngineHooks.Request, status: @escaping @Sendable (String) -> Void) async throws
        -> PromptEngineHooks.Result {
        guard let model = PromptModel(rawValue: request.target) else { throw PromptEngineRunError.unknownTarget(request.target) }
        var characterID: UUID?
        if !request.character.isEmpty {
            guard let c = savedCharacters().first(where: { $0.name.caseInsensitiveCompare(request.character) == .orderedSame }) else {
                throw PromptEngineRunError.noCharacter(request.character)
            }
            let fits = Self.characterModels(c.artModel.family)
            if !model.isVideo, !fits.contains(model) {
                throw PromptEngineRunError.wrongFamily(c.name, fits.map(\.rawValue).sorted())
            }
            characterID = c.id
        }
        status("Starting the language model…")
        let scripted = promptEngineNodeClient
        var key = LLMKey(serverID: "scripted", modelID: "scripted")
        if scripted == nil {
            for s in gpuServerIDs { await host.refreshLLM(s) }
            guard let k = defaultPromptEngineLLM else { throw PromptEngineRunError.noLLM }
            key = k
        }
        let session = PromptEngineSession(app: self, idea: request.idea, video: model.isVideo, fixedModel: model,
                                          characterID: characterID, llm: key)
        session.clientOverride = scripted
        session.aspect = PromptPreview.Aspect(rawValue: request.aspect)
        promptEngineNodeSession = session
        defer { if promptEngineNodeSession === session { promptEngineNodeSession = nil } }
        session.start()
        // The node's status line follows the run ("Try 2: looking").
        let watcher = Task { @MainActor in
            var last = ""
            while !Task.isCancelled {
                let s = session.record.status
                if s != last, !s.isEmpty { last = s; status(s) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        await withTaskCancellationHandler {
            await session.wait()
        } onCancel: {
            Task { @MainActor in session.stop() }
        }
        watcher.cancel()
        try Task.checkCancellation()
        if let e = session.error { throw PromptEngineRunError.failed(e) }
        guard let r = session.record.result, let best = r.best else {
            throw PromptEngineRunError.noTry(session.record.result?.notes ?? "")
        }
        let passed = r.verdicts.contains { $0.attempt == best.n && $0.pass }
        return PromptEngineHooks.Result(prompt: best.prompt, negative: best.negative,
                                        loras: best.loras.map { .init(id: $0.id, strength: $0.strength) }, seed: best.seed,
                                        model: best.variant,
                                        imageFile: try await pictureFile(of: best), passed: passed)
    }

    /// The try's picture: its own, or for a clip the picture it started from, else its first frame written beside it.
    private func pictureFile(of t: EngineTry) async throws -> String {
        guard t.model.isVideo else { return t.file }
        if let s = t.start, FileManager.default.fileExists(atPath: s) { return s }
        let url = URL(fileURLWithPath: t.file)
        guard let frame = await MediaFrames.video(url, at: [0]).first else { throw PromptEngineRunError.noFrame }
        let png = url.deletingPathExtension().appendingPathExtension("png")
        try MovieComposer.writePNG(frame, to: png)
        return png.path
    }
}

package enum PromptEngineRunError: Error, LocalizedError {
    case unknownTarget(String), noCharacter(String), wrongFamily(String, [String]), noLLM, failed(String), noTry(String), noFrame

    package var errorDescription: String? {
        switch self {
        case .unknownTarget(let t): "The Prompt Engine can't write for \(t)."
        case .noCharacter(let n): "There's no saved character called \(n)."
        case .wrongFamily(let n, let models): "\(n) is drawn on \(models.joined(separator: ", ")): pick one of those as the target."
        case .noLLM: "The prompt engine needs a language model that can see pictures, installed on a GPU server (Models)."
        case .failed(let e): "The prompt engine failed: \(e)"
        case .noTry(let notes): "The prompt engine made no draft" + (notes.isEmpty ? "." : ": \(notes)")
        case .noFrame: "The clip's first frame couldn't be read."
        }
    }
}
