import AIStudioLibrary
import AppKit
import CharacterCore
import LLMClient
import MGDesign
import MovieCore
import NodesStandard
import PromptStudio
import SwiftUI
import Characters
import StudioUI

/// A prompt chat's items in the chat header: the character its drafts draw, the model every draft must use, the
/// fine-tune and LoRAs pinned to every draft, and the drafts' shape ("Agent picks" leaves each to the agent).
package struct PromptHeaderItems: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    @AppStorage(ChatsModel.promptAskOverKey, store: AppDefaults.shared) private var askOver = ChatsModel.promptAskOverDefault

    package static func askTitle(_ usd: Double) -> String {
        usd <= 0 ? "Always ask" : "Ask over \(CostEstimate.format(usd))"
    }

    package var body: some View {
        let characters = model.host.promptsModel.savedCharacters()
        let character = doc.transcript.promptCharacterID.flatMap { id in characters.first { $0.id == id } }
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("No Character", checked: character == nil) { doc.transcript.promptCharacterID = nil; model.saveChat(doc) }
            if !characters.isEmpty { MGMenuItem.divider }
            for c in characters {
                MGMenuItem.button(c.name, checked: c.id == character?.id) { doc.transcript.promptCharacterID = c.id; model.saveChat(doc) }
            }
        } label: {
            HStack(spacing: 6) {
                if let character { CharacterAvatar(character, model: model.host.charactersModel, size: 18) }
                else { Image(systemName: "person.crop.circle").foregroundStyle(MG.secondaryLabel) }
                Text(character?.name ?? "No character").lineLimit(1)
                chevron
            }
        }
        .mgHelp("A saved character every draft draws, with their face reference and LoRAs")
        .mgTestAnchor("prompt-chat-character")
        let fixed = doc.promptFixedModel
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Agent Picks", checked: fixed == nil) { setModel(nil) }
            MGMenuItem.header("Pictures")
            for m in PromptModel.allCases where !m.isVideo && PromptPreview.nodeType(m) != nil {
                MGMenuItem.button(m.title, checked: m == fixed) { setModel(m) }
            }
            MGMenuItem.header("Video")
            for m in PromptModel.allCases where m.isVideo {
                MGMenuItem.button(m.title, checked: m == fixed) { setModel(m) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cube").foregroundStyle(MG.secondaryLabel)
                Text(fixed?.title ?? "Agent picks the model").lineLimit(1)
                chevron
            }
        }
        .mgHelp("The model every draft uses (a video model's first frame may still be drafted on a picture model)")
        .mgTestAnchor("prompt-chat-model")
        fineTuneMenu(fixed)
        loraMenu(fixed)
        let aspect = doc.promptAspect
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Agent Picks", checked: aspect == nil) { doc.transcript.promptAspect = nil; model.saveChat(doc) }
            for a in PromptPreview.Aspect.allCases {
                MGMenuItem.button(a.title, checked: a == aspect) { doc.transcript.promptAspect = a.rawValue; model.saveChat(doc) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "aspectratio").foregroundStyle(MG.secondaryLabel)
                Text(aspect?.title ?? "Any shape").lineLimit(1)
                chevron
            }
        }
        .mgHelp("The shape of every draft")
        if fixed == nil || (fixed.map { PromptPreview.fastVideoModels.contains($0) } ?? false) {
            let speed = doc.promptVideoSpeed
            MGMenuButton(kind: .bordered) {
                MGMenuItem.button("Agent Picks", checked: speed == nil) { doc.transcript.promptVideoSpeed = nil; model.saveChat(doc) }
                for s in ClipSpeed.allCases where s != .fastest || fixed == nil || fixed == .minimaxVideo {
                    MGMenuItem.button(s == .fastest && fixed == nil ? "Fastest (MiniMax H3)" : s.title, checked: s == speed) {
                        doc.transcript.promptVideoSpeed = s.rawValue; model.saveChat(doc)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "hare").foregroundStyle(MG.secondaryLabel)
                    Text(speed.map { "\($0.title) video" } ?? "Any video speed").lineLimit(1)
                    chevron
                }
            }
            .mgHelp("The speed of every video draft: Fastest (MiniMax H3's 4-step AnyFlow 2.0, about 0.6× Fast's GPU time), Fast (for iterating) or Quality (a final render)")
            .mgTestAnchor("prompt-chat-speed")
        }
        MGMenuButton(kind: .bordered) {
            for usd in ChatsModel.promptAskOverChoices {
                MGMenuItem.button(Self.askTitle(usd), checked: usd == askOver) { askOver = usd }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "dollarsign.circle").foregroundStyle(MG.secondaryLabel)
                Text(Self.askTitle(askOver)).lineLimit(1)
                chevron
            }
        }
        .mgHelp("Drafts estimated under this run without a cost card; dearer ones (clips, cold starts) still ask")
        .mgTestAnchor("prompt-chat-ask")
        if let key = doc.modelKey, let m = model.llm.model(key), m.vision != true {
            Label("Can't see its drafts", systemImage: "eye.slash")
                .font(.mgFootnote).foregroundStyle(MG.warning).lineLimit(1)
                .mgHelp("This language model has no vision: it can't look at the drafts to judge them. Pick a vision model.")
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
    }

    private func setModel(_ m: PromptModel?) {
        doc.transcript.promptModel = m?.rawValue
        model.saveChat(doc)
    }

    /// The fine-tune pinned to every draft on the model it runs on: the library's fine-tunes for the fixed picture
    /// model (all of them, by family, when the agent picks or a video model is fixed: its first frames are pictures).
    @ViewBuilder
    private func fineTuneMenu(_ fixed: PromptModel?) -> some View {
        let lib = model.host.promptsModel.loraLibrary
        let pinned = doc.transcript.promptFineTune
        let all = (lib?.items ?? []).filter { !PromptTools.fineTuneModels($0).isEmpty }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let picture = fixed.flatMap { $0.isVideo ? nil : $0 }
        let offered = picture.map { m in all.filter { PromptTools.fineTuneFits($0, m) } } ?? all
        let groups = Dictionary(grouping: offered) { PromptTools.fineTuneModels($0).first?.title ?? "" }
        let entry = pinned.flatMap { lib?.item($0) }
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Agent Picks", checked: pinned == nil) { setFineTune(nil) }
            if offered.isEmpty {
                MGMenuItem.divider
                MGMenuItem.header(picture.map { PromptPreview.takesFineTune($0) ? "No \($0.title) fine-tunes in the library (⇧⌘M)"
                                                                                : "\($0.title) takes no fine-tunes" }
                                  ?? "No fine-tunes in the library yet (⇧⌘M)")
            }
            for g in groups.keys.sorted() {
                MGMenuItem.header(g)
                for e in groups[g] ?? [] {
                    MGMenuItem.button(e.title, checked: e.id == pinned) { setFineTune(e.id) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "shippingbox").foregroundStyle(entry == nil ? MG.secondaryLabel : MG.accent)
                Text(entry?.title ?? (pinned == nil ? "Any fine-tune" : "Missing fine-tune")).lineLimit(1)
                chevron
            }
        }
        .mgHelp(entry.map { e in "Every draft on \(PromptTools.fineTuneModels(e).map(\.title).joined(separator: " or ")) uses \(e.title)" }
                ?? "A library fine-tune every draft on its model uses (Agent Picks: the agent chooses, or the base model)")
        .mgTestAnchor("prompt-chat-finetune")
    }

    private func setFineTune(_ id: String?) {
        doc.transcript.promptFineTune = id
        model.saveChat(doc)
    }

    static let loraStrengths: [Double] = [0.4, 0.6, 0.8, 1.0, 1.2]

    /// The LoRAs pinned to every draft: the library's LoRAs for the fixed model (all of them, by family, when the
    /// agent picks), up to `PromptPreview.maxLoRAs`, each with its strength.
    @ViewBuilder
    private func loraMenu(_ fixed: PromptModel?) -> some View {
        let lib = model.host.promptsModel.loraLibrary
        let pins = doc.transcript.promptLoRAs ?? []
        let family = fixed.flatMap { PromptBuilderDraft.loraFamily($0) }
        let offered = fixed == nil ? lib?.loras(for: nil) ?? [] : family.map { lib?.loras(for: $0) ?? [] } ?? []
        let groups = Dictionary(grouping: offered) { $0.family ?? "" }
        let full = pins.count >= PromptPreview.maxLoRAs
        let titles = pins.map { p in lib?.item(p.id)?.title ?? p.id }
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("No LoRAs", checked: pins.isEmpty) { setLoRAs([]) }
            if !pins.isEmpty {
                MGMenuItem.divider
                for p in pins {
                    MGMenuItem.menu("\(lib?.item(p.id)?.title ?? p.id) · \(Self.strengthText(p.strength))") {
                        for v in Self.loraStrengths {
                            MGMenuItem.button(Self.strengthText(v), checked: abs(v - p.strength) < 0.001) { setStrength(p.id, v) }
                        }
                        MGMenuItem.divider
                        MGMenuItem.button("Unpin") { setLoRAs(pins.filter { $0.id != p.id }) }
                    }
                }
            }
            if offered.isEmpty {
                MGMenuItem.divider
                MGMenuItem.header(fixed == nil ? "No LoRAs in the library yet (⇧⌘M)"
                                  : family == nil ? "\(fixed!.title) takes no LoRAs" : "No \(LoRASources.familyName(family)) LoRAs in the library (⇧⌘M)")
            }
            for f in groups.keys.sorted(by: { LoRASources.familyName($0.isEmpty ? nil : $0) < LoRASources.familyName($1.isEmpty ? nil : $1) }) {
                MGMenuItem.header(f.isEmpty ? "Any model" : LoRASources.familyName(f))
                for e in groups[f] ?? [] {
                    let on = pins.contains { $0.id == e.id }
                    MGMenuItem.button(family.flatMap { f in lib?.loraTitle(e, for: f) } ?? e.title, checked: on, enabled: on || !full) {
                        setLoRAs(on ? pins.filter { $0.id != e.id } : pins + [PromptLoRAPin(id: e.id)])
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(pins.isEmpty ? MG.secondaryLabel : MG.accent)
                Text(titles.isEmpty ? "No LoRAs" : titles.count == 1 ? titles[0] : "\(titles.count) LoRAs").lineLimit(1)
                chevron
            }
        }
        .mgHelp(titles.isEmpty ? "LoRAs every draft uses on the models they fit (the agent can still add its own)"
                : "Pinned to every draft they fit: " + zip(titles, pins).map { "\($0) at \(Self.strengthText($1.strength))" }.joined(separator: ", "))
        .mgTestAnchor("prompt-chat-loras")
    }

    static func strengthText(_ v: Double) -> String { String(format: "%.1f", v) }

    private func setLoRAs(_ pins: [PromptLoRAPin]) {
        doc.transcript.promptLoRAs = pins.isEmpty ? nil : Array(pins.prefix(PromptPreview.maxLoRAs))
        model.saveChat(doc)
    }

    private func setStrength(_ id: String, _ v: Double) {
        setLoRAs((doc.transcript.promptLoRAs ?? []).map { $0.id == id ? PromptLoRAPin(id: id, strength: v) : $0 })
    }
}

/// A prompt chat's record at the top of the chat: folded, what's happening, the number of tries and the drafts'
/// spend; open, the checklist and every try with its verdict and actions.
package struct PromptChatBar: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    @State private var open = PromptChatBar.openForSnapshot
    @State private var copied: Int?
    /// Snapshots render the bar open.
    package nonisolated(unsafe) static var openForSnapshot = false

    package var body: some View {
        let s = doc.promptShown
        let status = doc.isStreaming ? doc.promptRecord?.status ?? "" : ""
        if !s.tries.isEmpty || !status.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { open.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(MG.secondaryLabel)
                        Image(systemName: "wand.and.stars").foregroundStyle(MG.accent)
                        Text(s.tries.isEmpty ? "No tries yet" : "\(s.tries.count) \(s.tries.count == 1 ? "try" : "tries")")
                            .font(.mgCallout)
                        if !status.isEmpty {
                            Text(status).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text("Drafts \(CostEstimate.format(s.gpuUSD))").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            .mgHelp("What this chat's drafts cost on the GPU (the language model's cost is in the header)")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14).frame(height: 32)
                .mgTestAnchor("prompt-chat-bar")
                if open {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if !s.checklist.isEmpty {
                                MGFlowLayout(spacing: 6) {
                                    ForEach(s.checklist, id: \.self) { item in
                                        Text(item).font(.mgFootnote).padding(.horizontal, 10).frame(height: 24)
                                            .background(Capsule().fill(MG.fill))
                                    }
                                }
                            }
                            ForEach(s.tries.reversed()) { t in
                                PromptEngineTryCard(attempt: t, verdict: s.verdict(t.n), best: false, actions: actions(t))
                            }
                        }
                        .padding(.horizontal, 14).padding(.bottom, 10)
                    }
                    .frame(maxHeight: 380)
                }
                MGDivider()
            }
            .background(MG.windowBackground)
        }
    }

    private func actions(_ t: EngineTry) -> [PromptTryAction] {
        var out: [PromptTryAction] = []
        if let target = doc.promptTarget, model.host.canUseEngineTry(in: doc), t.model == target.model {
            out.append(PromptTryAction(title: "Use in Node") { model.host.useEngineTry(t, in: target) })
        }
        out += [
            PromptTryAction(title: copied == t.n ? "Copied" : "Copy Prompt") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(t.prompt, forType: .string)
                copied = t.n
            },
            PromptTryAction(title: "Open as Workflow") { model.host.promptsModel.openEngineTry(t) },
        ]
        if !t.model.isVideo {
            out.append(PromptTryAction(title: "Animate", disabled: doc.isStreaming) { model.sendText(doc, "Animate try \(t.n)") })
        }
        return out
    }
}

/// A prompt chat's cost sheet as a card above the composer: Run starts the draft, Cancel declines it.
package struct CostGateCard: View {
    let doc: ChatDocument
    let gate: CostGate

    package var body: some View {
        CostGateContent(gate: gate, onCancel: { doc.costGate = nil }, onRun: { _ in
            gate.run()
            doc.costGate = nil
        }, keyboard: false, runAnchor: "prompt-chat-gate-run")
        .padding(16)
        .frame(maxWidth: 620, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.card))
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous), color: MG.accent)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .mgTestAnchor("prompt-chat-gate")
    }
}

