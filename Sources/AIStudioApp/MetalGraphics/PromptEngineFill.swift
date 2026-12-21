import AppKit
import CharacterCore
import ChatKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import PromptStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Fills a Prompt Engine run card (MGStudios' `PromptEngineStore`) from a record's tries and verdicts: the prompt
/// chat's bar (`ChatMirror`) and the Studio agent's prompt card (its panel bridge) share it.
package enum PromptEngineFill {
    /// The tries, newest first, each with its picture, verdict, issues and the buttons `buttons` gives it.
    @MainActor package static func tries(_ engine: PromptEngineStore, _ s: PromptChatState, buttons: (EngineTry) -> [EngineTryButton]) {
        var items: [(String, AnyObject)] = []
        var ids: [String] = []
        for t in s.tries.reversed() {
            let id = "try:\(t.n)"
            let item: EngineTryItem = engine.lists.item(id) ?? EngineTryItem(id: id)
            put(item, \.title, "Try \(t.n)")
            let v = s.verdict(t.n)
            put(item, \.verdict, v.map { $0.pass ? "pass" : "needsWork" } ?? "")
            put(item, \.detail, "\(t.model.title) · seed \(t.seed)" + (t.loras.isEmpty ? "" : " · \(t.loras.count) LoRA\(t.loras.count == 1 ? "" : "s")")
                + (t.costUSD.map { " · \(CostEstimate.format($0))" } ?? ""))
            put(item, \.issues, v?.issues ?? [])
            put(item, \.next, (v?.change ?? "").isEmpty ? "" : "Next: \(v!.change)")
            put(item, \.prompt, t.prompt)
            put(item, \.negative, t.negative)
            put(item, \.isVideo, t.model.isVideo)
            item.setShape(t.aspect.rawValue)
            if !item.hasImage {
                let url = URL(fileURLWithPath: t.file)
                let picture = t.model.isVideo ? ChatsModel.posterURL(url) : url
                if let image = NSImage(contentsOf: picture) {
                    item.image = image
                    item.hasImage = true
                }
            }
            put(item, \.actions, buttons(t))
            ids.append(id)
            items.append((id, item))
        }
        engine.lists.setList("tries", ids, items: items)
    }
}
