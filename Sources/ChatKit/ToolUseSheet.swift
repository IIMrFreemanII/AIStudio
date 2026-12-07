import Agent
import AppKit
import MGDesign
import SwiftUI

/// Which tools the models call wrongly: per-tool failure counts from the local tool-call log (Settings > Tool use).
package struct ToolUseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var records: [ToolCallRecord] = []
    @State private var agent = ""
    @State private var modelName = ""
    @State private var selected: String?
    @State private var confirmClear = false

    package init() {}

    private var agents: [String] { Array(Set(records.map(\.agent))).sorted() }
    private var models: [String] { Array(Set(records.map(\.model))).sorted() }
    private var stats: [ToolStat] {
        ToolCallStats.summarize(records, model: modelName.isEmpty ? nil : modelName, agent: agent.isEmpty ? nil : agent)
    }

    private func percent(_ s: ToolStat) -> String { String(format: "%.0f%%", s.failureRate * 100) }

    package var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tool use").font(.mgHeadline)
                    Text("\(records.count) tool calls logged on this Mac").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                Spacer()
                Button("Reveal Log") { NSWorkspace.shared.activateFileViewerSelecting([ToolCallLog.shared.fileURL]) }
                    .buttonStyle(.mg(.bordered))
                Button("Clear…") { confirmClear = true }.buttonStyle(.mg(.bordered)).disabled(records.isEmpty)
                Button("Done") { dismiss() }.buttonStyle(.mg(.bordered)).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 10) {
                MGPicker(selection: $agent, options: [("", "All agents")] + agents.map { ($0, $0) }, maxWidth: 180)
                MGPicker(selection: $modelName, options: [("", "All models")] + models.map { ($0, $0) }, maxWidth: 260)
            }
            if stats.isEmpty {
                Spacer()
                Text("No tool calls logged yet.").foregroundStyle(MG.secondaryLabel).frame(maxWidth: .infinity)
                Spacer()
            } else {
                Table(stats, selection: $selected) {
                    TableColumn("Tool") { s in Text(s.tool).font(.mgCallout) }
                    TableColumn("Calls") { s in Text("\(s.calls)").monospacedDigit() }.width(50)
                    TableColumn("Failed") { s in Text("\(s.failed)").monospacedDigit() }.width(50)
                    TableColumn("Failed %") { s in Text(percent(s)).monospacedDigit() }.width(60)
                    TableColumn("Denied") { s in Text("\(s.denied)").monospacedDigit() }.width(50)
                    TableColumn("Most common error") { s in
                        Text(s.topErrors.first.map { "\($0.message) ×\($0.count)" } ?? "")
                            .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                    }
                }
                if let s = stats.first(where: { $0.tool == selected }) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.tool).font(.mgCallout)
                        if s.topErrors.isEmpty {
                            Text("No failures.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        }
                        ForEach(Array(s.topErrors.enumerated()), id: \.offset) { _, e in
                            Text("\(e.message) ×\(e.count)").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(width: 760, height: 480)
        .task { records = await ToolCallLog.shared.records() }
        .confirmationDialog("Clear the tool-call log?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) {
                Task {
                    await ToolCallLog.shared.clear()
                    records = []
                    selected = nil
                }
            }
        } message: {
            Text("This deletes the log on this Mac. It can't be undone.")
        }
    }
}

extension ToolStat: Identifiable {
    public var id: String { tool }
}
