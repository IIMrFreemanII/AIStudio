import Agent
import AppKit
import LLMClient

// What is left of the SwiftUI chat's tool cards: the tool facts the MetalGraphics chat and the runs share. The cards
// themselves are MGChat's since phase 5.4 (the Studio panel's since 5.10), and the side panel's diff and plan answer
// since 5.5. This file imports no SwiftUI.

/// Facts about tool calls (the cards are MGChat's).
package enum ToolCard {
    /// Tools that only look (read, list, search, fetch): back to back, they group into one line (`StepLayout`).
    static let lookTools: Set<String> = ["read_file", "list_files", "search", "web_fetch", "web_search", "open_page",
                                         "use_skill", "code_graph", "command_output", "list_sessions", "read_terminal",
                                         "ui_apps", "ui_elements", "ui_screenshot"]

    /// The model files among a result's files: every glb, and the usdz that have no glb of the same name beside them.
    package static func modelFiles(_ names: [String]) -> [String] {
        let glbs = Set(names.filter { ($0 as NSString).pathExtension.lowercased() == "glb" }
            .map { ($0 as NSString).deletingPathExtension })
        return names.filter {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ext == "glb" || (ext == "usdz" && !glbs.contains(($0 as NSString).deletingPathExtension))
        }
    }

    /// A card's name for a model file: "3f2a91c0-v3.glb" → "3D model · v3"; anything else → "3D model".
    package static func model3DTitle(_ name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let parts = base.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].count == 8, parts[0].allSatisfy(\.isHexDigit),
           parts[1].hasPrefix("v"), let n = Int(parts[1].dropFirst()) {
            return "3D model · v\(n)"
        }
        return "3D model"
    }
}

/// A plan as the chat shows it.
package enum PlanPreview {
    /// A long plan's first lines, shown collapsed (nil: short enough to show whole). Only these are laid out, so a
    /// long plan doesn't slow the chat down.
    package static func collapsed(_ plan: String) -> (text: String, hidden: Int)? {
        CollapsedText.of(plan, overLines: 24, overChars: 2400, showLines: 14, showChars: 1400).map { ($0.text, $0.hidden) }
    }
}

extension PermissionMode {
    /// The next mode for ⇧⇥: Ask → Auto-accept Edits → Auto → Plan → Ask (Bypass only from the menu; from it, back to
    /// Ask). Without `auto` (graph helpers: no reviewer) Auto is skipped.
    package func cycled(auto: Bool = true) -> PermissionMode {
        switch self {
        case .ask: return .acceptEdits
        case .acceptEdits: return auto ? .auto : .plan
        case .auto: return .plan
        case .plan, .bypass: return .ask
        }
    }
}

extension ChatDocument {
    /// The run a `flow` tool call started: remembered, else named in the call's result ("(run 1a2b3c4d)").
    @MainActor package func flowRunID(for call: ToolCall, result: ChatTurn?) -> String? {
        if let id = flowRunByCall[call.id] { return id }
        guard let t = result?.text, let r = t.range(of: "(run ") else { return nil }
        let id = t[r.upperBound...].prefix { $0 != ")" }
        return id.isEmpty ? nil : String(id)
    }
}
