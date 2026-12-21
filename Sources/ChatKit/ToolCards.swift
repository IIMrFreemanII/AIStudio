import Agent
import AppKit
import LLMClient
import MGDesign
import SwiftUI

// What is left of the SwiftUI chat's tool cards: the diff and the plan's answer the coding chat's side panel still
// draws (`GitChangesPane`, `PlansPane`), and the tool facts the MetalGraphics chat and the runs share. The cards
// themselves are MGChat's since phase 5.4 (the Studio panel's since 5.10).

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

/// A unified diff: line numbers, a +/− column, added lines green and removed ones red, ⋯ between hunks.
/// At most `rowLimit` lines are drawn, with a note giving the total: a huge diff (a big untracked file in the Changes
/// pane) laid out as one stack of 200 000 rows crashed the app.
package struct DiffView: View {
    let diff: String
    var maxHeight: CGFloat? = 320

    package init(diff: String, maxHeight: CGFloat? = 320) { self.diff = diff; self.maxHeight = maxHeight }

    static let rowLimit = 5000

    package var body: some View {
        let all = DiffNumbers.rows(diff)
        let rows = all.count > Self.rowLimit ? Array(all.prefix(Self.rowLimit)) : all
        let digits = String(rows.compactMap(\.number).max() ?? 0).count
        let numbered = rows.contains { $0.number != nil }
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    if row.gap {
                        Text("⋯").font(.mgMono).foregroundStyle(MG.tertiaryLabel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, numbered ? CGFloat(digits) * 8 + 14 : 6)
                    } else {
                        let tint = row.sign == "+" ? MG.success : row.sign == "-" ? MG.destructive : MG.secondaryLabel
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            if numbered {
                                Text(row.number.map(String.init) ?? "")
                                    .foregroundStyle(MG.tertiaryLabel)
                                    .frame(width: CGFloat(digits) * 8, alignment: .trailing)
                                    .padding(.trailing, 6)
                            }
                            Text(row.sign.map(String.init) ?? " ").foregroundStyle(tint).frame(width: 12, alignment: .leading)
                            Text(row.text.isEmpty ? " " : row.text).foregroundStyle(tint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.mgMono)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(row.sign == "+" ? MG.success.opacity(0.10) : row.sign == "-" ? MG.destructive.opacity(0.10) : .clear)
                    }
                }
                if all.count > rows.count {
                    Text("Showing the first \(rows.count.formatted()) of \(all.count.formatted()) lines. Open the file to see the rest.")
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        .padding(.horizontal, 6).padding(.vertical, 8)
                        .mgTestAnchor("diff-truncated")
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxHeight: maxHeight ?? .infinity)
        .mgScrollIndicators()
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

/// Approve (in a mode) or keep planning (with a note): the answer to a plan waiting for approval.
package struct PlanAnswerControls: View {
    let doc: ChatDocument
    @State private var note = ""

    package init(doc: ChatDocument) { self.doc = doc }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("Approve, Auto-accept Edits") { doc.answerPlan(.approve(.acceptEdits)) }
                    .buttonStyle(.mg(.prominent)).keyboardShortcut(.defaultAction)
                Button("Approve, Ask Each Time") { doc.answerPlan(.approve(.ask)) }.buttonStyle(.mg(.bordered))
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                TextField("Note for the agent (optional)", text: $note)
                    .textFieldStyle(.roundedBorder).font(.mgBody)
                    .onSubmit { keepPlanning() }
                Button("Keep Planning") { keepPlanning() }.buttonStyle(.mg(.bordered))
            }
        }
    }

    func keepPlanning() {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        doc.answerPlan(.keepPlanning(n.isEmpty ? nil : n))
    }
}
