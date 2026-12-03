import MGDesign
import MovieCore
import SwiftUI

package enum MovieFormat {
    /// "1:05", "0:08", "1:02:05".
    package static func time(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    package static func seconds(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s)) s" : String(format: "%.1f s", s)
    }
}

/// What a stage will spend, before it runs: Cancel, or Run for the estimated amount.
package struct CostGateSheet: View {
    package let gate: CostGate
    /// The movie's spend so far and its budget, to warn when the run would pass it.
    package var spent: Double = 0
    package var budget: Double? = nil
    package init(gate: CostGate, spent: Double = 0, budget: Double? = nil) {
        self.gate = gate; self.spent = spent; self.budget = budget
    }
    @Environment(\.mgDismiss) private var dismiss

    package var body: some View {
        CostGateContent(gate: gate, spent: spent, budget: budget, onCancel: { dismiss() }, onRun: { plan in
            let (run, choose) = (gate.run, gate.choose)
            dismiss()
            if let plan { choose(plan) }
            run()
        })
        .padding(20)
        .frame(width: 520)
        .mgTestAnchor("movie-cost-gate")
    }
}

/// A cost sheet's contents: the title, the plans to pick from, the lines and total, the budget warning, the notes,
/// and Cancel / Run. The sheet wraps it; a prompt chat shows it as a card above the composer (`CostGateCard`).
package struct CostGateContent: View {
    package let gate: CostGate
    package var spent: Double = 0
    package var budget: Double? = nil
    package let onCancel: () -> Void
    /// Run, with the chosen plan's `parallel` (nil: the estimate has no plans to pick from).
    package let onRun: (Int?) -> Void
    /// Return / Esc press Run / Cancel (a sheet); off in a card, where Return sends the message being typed.
    package var keyboard = true
    package var runAnchor = "movie-gate-run"
    package init(gate: CostGate, spent: Double = 0, budget: Double? = nil, onCancel: @escaping () -> Void,
                 onRun: @escaping (Int?) -> Void, keyboard: Bool = true, runAnchor: String = "movie-gate-run") {
        self.gate = gate; self.spent = spent; self.budget = budget; self.onCancel = onCancel; self.onRun = onRun
        self.keyboard = keyboard; self.runAnchor = runAnchor
    }
    /// The chosen plan's `parallel`, when the estimate offers a choice.
    @State private var chosen: Int?

    /// The lines and total shown: the chosen plan's.
    private var lines: [CostEstimate.Line] {
        gate.estimate.plans.first { $0.parallel == chosen }?.lines ?? gate.estimate.lines
    }
    private var usd: Double { lines.reduce(0) { $0 + $1.usd } }
    private var seconds: Double { lines.reduce(0) { $0 + $1.seconds } }

    private func planTitle(_ plan: CostEstimate.Plan) -> String {
        let gpus = plan.parallel == 1 ? "One GPU each" : "Up to \(plan.parallel) GPUs at once"
        return "\(gpus) · ≈ \(CostEstimate.format(plan.usd)) · done in ~\(MovieFormat.time(plan.wallSeconds))"
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(gate.estimate.title).font(.mgTitle3)
            Text("This runs on a cloud GPU and costs money. Nothing starts until you press Run.")
                .font(.mgCallout).foregroundStyle(MG.secondaryLabel)
            if gate.estimate.plans.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(gate.estimate.plans) { plan in
                        Button {
                            chosen = plan.parallel
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: chosen == plan.parallel ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(chosen == plan.parallel ? MG.accent : MG.tertiaryLabel)
                                Text(planTitle(plan)).font(.mgCallout)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .mgTestAnchor("movie-gate-plan-\(plan.parallel)")
                        .mgHelp(plan.parallel == 1 ? "Cheapest: one GPU per kind of job, the jobs one after another"
                                : "Sooner: each extra GPU loads the model and stays up after its last job, so it costs more")
                    }
                }
            }
            VStack(spacing: 0) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text("Work"); Text("Jobs"); Text("GPU"); Text("GPU time"); Text("Est.").gridColumnAlignment(.trailing)
                    }
                    .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
                    ForEach(lines) { line in
                        GridRow {
                            Text(line.label)
                            Text("\(line.count)").monospacedDigit()
                            Text(line.gpu)
                            Text(MovieFormat.time(line.seconds)).monospacedDigit()
                            Text(CostEstimate.format(line.usd)).monospacedDigit()
                        }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text("Total").font(.mgHeadline)
                        Text(""); Text("")
                        Text(MovieFormat.time(seconds)).monospacedDigit()
                        Text("≈ " + CostEstimate.format(usd)).font(.mgHeadline).monospacedDigit()
                    }
                }
                .font(.mgBody)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.fill))
            if let budget, spent + usd > budget + 0.005 {
                Label("This run would take the movie past its \(CostEstimate.format(budget)) budget: "
                      + "\(CostEstimate.format(spent)) spent + \(CostEstimate.format(usd)) = \(CostEstimate.format(spent + usd)).",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.mgCallout).foregroundStyle(MG.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .mgTestAnchor("movie-gate-budget")
            }
            if !gate.estimate.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(gate.estimate.notes, id: \.self) { Text("• " + $0) }
                }
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(keyboard ? .cancelAction : nil)
                // No amount when the price isn't known (the estimate's notes say so), rather than "≈ $0.00".
                Button(usd > 0 ? "Run (≈ \(CostEstimate.format(usd)))" : "Run") { onRun(chosen) }
                    .buttonStyle(.mg(.prominent))
                    .keyboardShortcut(keyboard ? .defaultAction : nil)
                    .mgTestAnchor(runAnchor)
            }
        }
        .onAppear {
            // The estimate's own pick (one GPU unless several save real waiting).
            if !gate.estimate.plans.isEmpty {
                chosen = gate.estimate.plans.first { $0.lines == gate.estimate.lines }?.parallel
            }
        }
    }
}
