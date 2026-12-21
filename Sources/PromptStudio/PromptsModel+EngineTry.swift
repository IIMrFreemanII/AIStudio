import Foundation
import CharacterCore
import GraphRuntime
import LLMClient
import MovieCore

extension PromptsModel {
    /// A try as a new workflow tab: its model's Cloud node with the prompt, negative, seed, size, fine-tune and LoRAs.
    package func openEngineTry(_ t: EngineTry) {
        if t.model.isVideo {
            let start = t.start.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            guard let template = PromptPreview.videoTemplate(t.model, start: start != nil, loras: t.loras.count,
                                                             fast: t.fast) else { return }
            var values = PromptPreview.videoValues(WrittenPrompt(prompt: t.prompt, negative: t.negative), model: t.model, seed: t.seed,
                                                   aspect: t.aspect, seconds: PromptPreview.videoSeconds(t.model, asked: nil),
                                                   server: gpuServerIDs.first ?? "",
                                                   fineTune: t.variant.isEmpty ? nil : t.variant, start: start)
            values.merge(PromptPreview.loraValues(t.loras.map { (id: $0.id, strength: $0.strength) })) { $1 }
            guard let graph = try? template.bind(values, optional: Set(values.keys), remove: []) else { return }
            host.openWorkflowTab(graph, name: "Prompt Engine try \(t.n)")
            return
        }
        guard let template = PromptPreview.template(t.model, negative: !t.negative.isEmpty, fast: t.fast, loras: t.loras.count)
        else { return }
        var values = PromptPreview.values(WrittenPrompt(prompt: t.prompt, negative: t.negative), model: t.model, seed: t.seed,
                                          aspect: t.aspect, server: gpuServerIDs.first ?? "",
                                          fineTune: t.variant.isEmpty ? nil : t.variant)
        values.merge(PromptPreview.loraValues(t.loras.map { (id: $0.id, strength: $0.strength) })) { $1 }
        guard let graph = try? template.bind(values, optional: Set(values.keys), remove: []) else { return }
        host.openWorkflowTab(graph, name: "Prompt Engine try \(t.n)")
    }
}
