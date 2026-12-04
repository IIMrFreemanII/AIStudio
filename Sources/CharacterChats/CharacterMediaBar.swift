import CharacterCore
import LLMClient
import MGDesign
import MovieCore
import SwiftUI
import Characters
import ChatKit

/// Above the composer of a character chat: the media waiting for the user's OK (videos and video messages always,
/// photos and voice messages over the automatic limit), one row each with Make It (Take It for a photo) and Skip.
package struct CharacterMediaBar: View {
    let doc: ChatDocument

    package init(doc: ChatDocument) { self.doc = doc }
    @Environment(ChatsModel.self) private var model

    private struct Item: Identifiable {
        var turn: UUID
        var media: ChatMedia
        var name: String
        var id: UUID { media.id }
    }

    private var items: [Item] {
        doc.transcript.turns.flatMap { t in
            (t.media ?? []).filter { $0.status == .waiting }.map { m in
                Item(turn: t.id, media: m, name: t.speaker.flatMap { model.host.charactersModel.character($0)?.name } ?? "Your character")
            }
        }
    }

    /// The newest photos and videos made in Fast that can be made again in Quality (not already redone), at most 3.
    private var redoable: [Item] {
        let all = doc.transcript.turns.flatMap { $0.media ?? [] }
        let redone = Set(all.compactMap { m in m.recipe.flatMap { $0.fast ? nil : "\($0.seed)|\($0.prompt)" } })
        var out: [Item] = []
        for t in doc.transcript.turns.reversed() where t.role == .assistant {
            guard let who = t.speaker.flatMap({ model.host.charactersModel.character($0) }) else { continue }
            for m in (t.media ?? []).reversed() where model.canRedoInQuality(m, character: who) {
                guard let r = m.recipe, !redone.contains("\(r.seed)|\(r.prompt)") else { continue }
                out.append(Item(turn: t.id, media: m, name: who.name))
                if out.count == 3 { return out }
            }
        }
        return out
    }

    package var body: some View {
        let waiting = items
        let redo = redoable
        VStack(spacing: 0) {
            if !redo.isEmpty {
                MGDivider()
                ForEach(redo) { item in
                    HStack(spacing: 8) {
                        let kind = CharacterCore.MediaKind(rawValue: item.media.kind) ?? .photo
                        let l = CharacterDisplay.label(kind)
                        Text("\(l.icon) \(l.name) made in Fast")
                            .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Quality") { model.redoInQuality(doc, turnID: item.turn, mediaID: item.id) }
                            .buttonStyle(.mg(.bordered))
                            .mgHelp(kind == .photo ? "Make this photo again with 40 steps and guidance (same prompt and seed)"
                                    : "Make this clip again with 40 steps and guidance (same picture, prompt and seed): about 10× the GPU time")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
            }
            waitingRows(waiting)
        }
    }

    @ViewBuilder private func waitingRows(_ waiting: [Item]) -> some View {
        if !waiting.isEmpty {
            VStack(spacing: 0) {
                MGDivider()
                ForEach(waiting) { item in
                    HStack(spacing: 8) {
                        let kind = CharacterCore.MediaKind(rawValue: item.media.kind) ?? .photo
                        let l = CharacterDisplay.label(kind)
                        Text("\(l.icon) \(item.name) wants to send \(kind == .photo ? "a photo" : "a \(l.name.lowercased())")"
                             + (item.media.estimateUSD.map { " · about \(CostEstimate.format($0))" } ?? ""))
                            .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Skip") { model.skipMedia(doc, turnID: item.turn, mediaID: item.id) }
                            .buttonStyle(.mg(.bordered))
                        Button(kind == .photo ? "Take It" : "Make It") {
                            model.approveMedia(doc, turnID: item.turn, mediaID: item.id)
                        }
                        .buttonStyle(.mg(.prominent))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
            }
            .background(MG.accent.opacity(0.06))
            .mgTestAnchor("character-media-bar")
        }
    }
}
