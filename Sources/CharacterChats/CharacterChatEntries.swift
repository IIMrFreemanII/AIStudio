import CharacterCore
import Characters
import ChatKit
import Foundation
import LLMClient
import AIStudioLibrary
import MovieCore

// A character chat's header items and media bar as data (`ChatHeaderEntry`, `ChatBarEntry`), for the MetalGraphics
// chat (docs/metalgraphics-migration-plan.md, phase 5.4). No SwiftUI: `CharacterHeaderItems` and `CharacterMediaBar`
// drew the same until the SwiftUI chat goes.

extension ChatsModel {
    /// Who you're talking to (edit them, their memory), the scene, and how you two get along.
    @MainActor package func characterHeaderEntries(_ doc: ChatDocument) -> [ChatHeaderEntry] {
        guard doc.isCharacter else { return [] }
        let people = self.characters(of: doc)
        let characters = self.host.charactersModel
        let store = characters.characterStore
        var who: [MenuEntry] = []
        if people.count == 1, let first = people.first {
            who.append(.button("Edit Character…", icon: "pencil") { characters.editingCharacter = CharacterEdit(character: first, isNew: false) })
            who.append(.button("Memory…", icon: "brain") { characters.memoryCharacter = CharacterRef(id: first.id) })
        } else if !people.isEmpty {
            for c in people {
                who.append(.header(c.name))
                who.append(.button("Edit \(c.name)…", icon: "pencil") { characters.editingCharacter = CharacterEdit(character: c, isNew: false) })
                who.append(.button("\(c.name)'s Memory…", icon: "brain") { characters.memoryCharacter = CharacterRef(id: c.id) })
            }
        } else {
            who.append(.header("This character was deleted"))
        }
        var out = [ChatHeaderEntry(id: "characters", title: people.isEmpty ? "Deleted character" : ListFormatter.localizedString(byJoining: people.map(\.name)),
                                   symbol: "person.crop.circle", help: "Who you're talking to: edit them, or see what they remember", menu: who)]
        let scene = self.scene(of: doc)
        var scenes: [MenuEntry] = []
        for s in store.scenarios() {
            scenes.append(.button(s.title, checked: s.id == doc.transcript.sceneID) { [weak self] in self?.setScene(s.id, for: doc) })
        }
        out.append(ChatHeaderEntry(id: "scene", title: scene?.title ?? "No scene", symbol: "sparkles",
                                   help: "Where and when this chat happens; it shapes their replies", menu: scenes))
        if people.count == 1, let first = people.first {
            let r = store.memory(first.id).relationship
            out.append(ChatHeaderEntry(id: "relationship", title: "\(r.stage.label) · \(r.affection)♥", help: "How close you two are (change it in Memory…)"))
        }
        return out
    }

    /// The media waiting for the user's OK, and the newest made in Fast that can be made again in Quality.
    @MainActor package func characterBarEntries(_ doc: ChatDocument) -> [ChatBarEntry] {
        guard doc.isCharacter else { return [] }
        let characters = self.host.charactersModel
        var out: [ChatBarEntry] = []
        // Redo in Quality: the newest three not redone yet.
        let all = doc.transcript.turns.flatMap { $0.media ?? [] }
        let redone = Set(all.compactMap { m in m.recipe.flatMap { $0.fast ? nil : "\($0.seed)|\($0.prompt)" } })
        var redo = 0
        outer: for t in doc.transcript.turns.reversed() where t.role == .assistant {
            guard let who = t.speaker.flatMap({ characters.character($0) }) else { continue }
            for m in (t.media ?? []).reversed() where self.canRedoInQuality(m, character: who) {
                guard let r = m.recipe, !redone.contains("\(r.seed)|\(r.prompt)") else { continue }
                let kind = CharacterCore.MediaKind(rawValue: m.kind) ?? .photo
                let l = CharacterDisplay.label(kind)
                let turn = t.id
                out.append(ChatBarEntry(id: "redo:" + m.id.uuidString, text: "\(l.icon) \(l.name) made in Fast", buttons: [
                    .init(title: "Quality", help: kind == .photo ? "Make this photo again with 40 steps and guidance (same prompt and seed)"
                          : "Make this clip again with 40 steps and guidance (same picture, prompt and seed): about 10× the GPU time") {
                        [weak self] in self?.redoInQuality(doc, turnID: turn, mediaID: m.id)
                    },
                ]))
                redo += 1
                if redo == 3 { break outer }
            }
        }
        for t in doc.transcript.turns {
            for m in (t.media ?? []) where m.status == .waiting {
                let name = t.speaker.flatMap { characters.character($0)?.name } ?? "Your character"
                let kind = CharacterCore.MediaKind(rawValue: m.kind) ?? .photo
                let l = CharacterDisplay.label(kind)
                let turn = t.id
                let text = "\(l.icon) \(name) wants to send \(kind == .photo ? "a photo" : "a \(l.name.lowercased())")"
                    + (m.estimateUSD.map { " · about \(CostEstimate.format($0))" } ?? "")
                out.append(ChatBarEntry(id: "wait:" + m.id.uuidString, text: text, buttons: [
                    .init(title: "Skip") { [weak self] in self?.skipMedia(doc, turnID: turn, mediaID: m.id) },
                    .init(title: kind == .photo ? "Take It" : "Make It", prominent: true) { [weak self] in
                        self?.approveMedia(doc, turnID: turn, mediaID: m.id)
                    },
                ]))
            }
        }
        return out
    }
}
