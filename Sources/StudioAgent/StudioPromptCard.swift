import AIStudioAppCore
import Agent
import MGDesign
import MovieCore
import PromptStudio
import StudioUI
import SwiftUI

/// The prompt tools' work in the latest reply that used them, under the plan: one line per actor (status, tries,
/// spend); unfolded, each actor's checklist and drafts with their verdicts.
package struct StudioPromptCard: View {
    let studio: StudioController
    @State private var folded: Bool

    package init(studio: StudioController, folded: Bool = true) {
        self.studio = studio
        _folded = State(initialValue: folded)
    }

    package var body: some View {
        let runs = studio.promptRuns.filter { !$0.record.checklist.isEmpty || !$0.record.tries.isEmpty }
        if !runs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.stars").foregroundStyle(MG.secondaryLabel)
                    Text("Prompt drafts").font(.mgHeadline)
                    Spacer(minLength: 4)
                    let spent = runs.reduce(0) { $0 + $1.record.gpuUSD }
                    if spent > 0 {
                        Text(CostEstimate.format(spent)).font(.mgFootnote.monospacedDigit()).foregroundStyle(MG.secondaryLabel)
                            .mgHelp("Spent on drafts in this reply")
                    }
                    Button { folded.toggle() } label: { Image(systemName: folded ? "chevron.down" : "chevron.up") }
                        .buttonStyle(.mg(.icon)).controlSize(.small)
                        .mgHelp(folded ? "Show the checklists and drafts" : "Hide the checklists and drafts")
                        .mgTarget("studio-prompt-card-fold")
                }
                if folded {
                    ForEach(runs) { run in line(run) }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(runs) { run in
                                if runs.count > 1 || !run.actor.isArchitect {
                                    Text(run.actor.label).font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                                }
                                PromptEngineRunView(running: studio.isWorking && !run.record.status.isEmpty, error: nil,
                                                    record: run.record, useTitle: "", onUse: nil, copied: .constant(false))
                            }
                        }
                    }
                    .frame(maxHeight: 380)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.controlBackground.opacity(0.6)))
            .mgHairline(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .mgTarget("studio-prompt-card")
        }
    }

    private func line(_ run: StudioPromptRun) -> some View {
        let r = run.record
        let passed = r.verdicts.contains { $0.pass }
        return HStack(spacing: 6) {
            StudioOrb(actor: run.actor, state: .idle, size: 14, pace: studio.pace, still: true)
            Text(run.actor.label).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Text(r.status.isEmpty ? "Checklist set" : r.status).font(.mgFootnote).lineLimit(1)
            Spacer(minLength: 4)
            if passed { Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.success).font(.mgFootnote) }
            Text("\(r.tries.count) \(r.tries.count == 1 ? "try" : "tries")")
                .font(.mgFootnote.monospacedDigit()).foregroundStyle(MG.secondaryLabel)
        }
    }
}
