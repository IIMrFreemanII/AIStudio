import AppKit
import CharacterCore
import GraphRuntime
import ImageIO
import LLMClient
import MGDesign
import MovieCore
import SwiftUI

/// One run: status, checklist, the tries with their verdicts, and the result. Shown by the Studio panel's prompt
/// card (an actor's record).
package struct PromptEngineRunView: View {
    @Environment(PromptsModel.self) private var app
    let running: Bool
    let error: String?
    let record: PromptEngineRecord
    var useTitle: String
    var onUse: ((EngineTry) -> Void)?
    @Binding var copied: Bool

    package init(running: Bool, error: String?, record: PromptEngineRecord, useTitle: String,
                 onUse: ((EngineTry) -> Void)?, copied: Binding<Bool>) {
        self.running = running; self.error = error; self.record = record; self.useTitle = useTitle
        self.onUse = onUse; self._copied = copied
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if running { ProgressView().controlSize(.small) }
                Text(record.status.isEmpty ? "Waiting" : record.status).font(.mgCallout).lineLimit(2)
                Spacer()
                Text("Spent \(CostEstimate.format(record.gpuUSD + record.llmUSD))")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    .mgHelp("GPU \(CostEstimate.format(record.gpuUSD)) for drafts, \(CostEstimate.format(record.llmUSD)) for the language model.")
            }
            if let e = error { Text(e).font(.mgCallout).foregroundStyle(MG.destructive) }
            if !record.checklist.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Checklist").font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                    MGFlowLayout(spacing: 6) {
                        ForEach(record.checklist, id: \.self) { item in
                            Text(item).font(.mgFootnote).padding(.horizontal, 10).frame(height: 24)
                                .background(Capsule().fill(MG.fill))
                        }
                    }
                }
            }
            if let r = record.result { result(r) }
            ForEach(record.tries.reversed()) { t in
                PromptEngineTryCard(attempt: t, verdict: record.verdict(t.n), best: record.result?.best?.n == t.n)
            }
        }
    }

    @ViewBuilder
    private func result(_ r: EngineResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let best = r.best {
                Text("Result: try \(best.n) on \(best.model.title)").font(.mgHeadline)
                if !r.notes.isEmpty {
                    Text(r.notes).font(.mgCallout).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(copied ? "Copied" : "Copy Prompt") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(best.prompt, forType: .string)
                        copied = true
                    }
                    .fixedSize()
                    Button("Open as Workflow") { app.openEngineTry(best) }
                        .fixedSize()
                        .mgHelp("A new workflow tab with this model, prompt, LoRAs and seed.")
                    Spacer(minLength: 0)
                    if let onUse {
                        Button(useTitle) { onUse(best) }.buttonStyle(.mg(.prominent)).fixedSize()
                    }
                }
            } else {
                Text("No result").font(.mgHeadline)
                Text(r.notes.isEmpty ? "The run ended without a draft." : r.notes).font(.mgCallout).foregroundStyle(MG.secondaryLabel)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(MG.card))
        .mgHairline(RoundedRectangle(cornerRadius: 8), color: MG.border)
    }
}

/// A button under a try (a prompt chat's Copy Prompt, Open as Workflow, Animate).
package struct PromptTryAction: Identifiable {
    package var id: String { title }
    package let title: String
    package var disabled = false
    package let run: () -> Void

    package init(title: String, disabled: Bool = false, run: @escaping () -> Void) {
        self.title = title; self.disabled = disabled; self.run = run
    }
}

/// One draft: its picture, settings, and what the engine thought of it.
package struct PromptEngineTryCard: View {
    package let attempt: EngineTry
    package let verdict: EngineVerdict?
    package let best: Bool
    package var actions: [PromptTryAction] = []

    package init(attempt: EngineTry, verdict: EngineVerdict?, best: Bool, actions: [PromptTryAction] = []) {
        self.attempt = attempt; self.verdict = verdict; self.best = best; self.actions = actions
    }
    @State private var image: CGImage?
    @State private var showPrompt = false

    package var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(MG.fill)
                }
            }
            .frame(width: thumbSize.width, height: thumbSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: attempt.file)) }
            .mgHelp(attempt.model.isVideo ? "Open the clip" : "Open the picture")
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Try \(attempt.n)").font(.mgHeadline)
                    badge
                    if best { Text("Chosen").font(.mgFootnote).foregroundStyle(MG.accent) }
                }
                Text("\(attempt.model.title) · seed \(attempt.seed)"
                     + (attempt.loras.isEmpty ? "" : " · \(attempt.loras.count) LoRA\(attempt.loras.count == 1 ? "" : "s")")
                     + (attempt.costUSD.map { " · \(CostEstimate.format($0))" } ?? ""))
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                if let v = verdict {
                    ForEach(v.issues, id: \.self) { i in
                        Label(i, systemImage: "xmark.circle").font(.mgFootnote).foregroundStyle(MG.label)
                    }
                    if !v.change.isEmpty {
                        Text("Next: \(v.change)").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button(showPrompt ? "Hide Prompt" : "Show Prompt") { showPrompt.toggle() }
                    .buttonStyle(.plain).font(.mgFootnote).foregroundStyle(MG.accent).fixedSize()
                if showPrompt {
                    Text(attempt.prompt).font(.mgFootnote).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if !attempt.negative.isEmpty {
                        Text("Negative: " + attempt.negative).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !actions.isEmpty {
                    MGFlowLayout(spacing: 8) {
                        ForEach(actions) { a in
                            Button(a.title, action: a.run).controlSize(.small).fixedSize().disabled(a.disabled)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(MG.card))
        .mgHairline(RoundedRectangle(cornerRadius: 8), color: best ? MG.accent : MG.border)
        .task(id: attempt.file) { image = await Self.thumbnail(attempt.file) }
    }

    /// The picture's box, in the try's shape.
    private var thumbSize: CGSize {
        switch attempt.aspect {
        case .landscape: CGSize(width: 200, height: 125)
        case .square: CGSize(width: 150, height: 150)
        default: CGSize(width: 120, height: 170)
        }
    }

    @ViewBuilder
    private var badge: some View {
        if let v = verdict {
            Text(v.pass ? "Passed" : "Needs work").font(.mgFootnote)
                .foregroundStyle(v.pass ? MG.success : MG.warning)
        } else {
            Text("Checking…").font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
        }
    }

    private static func thumbnail(_ path: String) async -> CGImage? {
        let url = URL(fileURLWithPath: path)
        if MediaFrames.isVideo(url) { return await MediaFrames.video(url, at: [0.1]).first }
        return await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 480,
            ] as CFDictionary)
        }.value
    }
}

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
