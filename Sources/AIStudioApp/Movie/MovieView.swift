import MGDesign
import MovieCore
import SwiftUI

/// A movie in the main area: the stages on the left (each unlocks when the one before is approved), the stage's
/// page on the right, and what's running on top of it.
struct MovieView: View {
    @Environment(AppModel.self) private var model
    @Bindable var doc: MovieDocument

    var body: some View {
        HStack(spacing: 0) {
            MovieStageRail(doc: doc)
                .frame(width: 196)
                .background(MG.groupedBackground)
            MGDivider(vertical: true)
            VStack(spacing: 0) {
                if let job = doc.job { MovieJobBar(job: job) { model.stopMovieJob(doc) } }
                if let error = doc.error { MovieErrorBar(message: error) { doc.error = nil } }
                if doc.stage.isPerSequence && doc.movie.sequences.count > 1 { MovieSequenceBar(doc: doc) }
                Group {
                    switch doc.stage {
                    case .idea: MovieIdeaPage(doc: doc)
                    case .story: MovieStoryPage(doc: doc)
                    case .script: MovieScriptPage(doc: doc)
                    case .shots: MovieShotsPage(doc: doc)
                    case .cast: MovieCastPage(doc: doc)
                    case .keyframes: MovieKeyframesPage(doc: doc)
                    case .voices: MovieVoicesPage(doc: doc)
                    case .video: MovieClipsPage(doc: doc)
                    case .sound: MovieSoundPage(doc: doc)
                    case .edit: MovieEditPage(doc: doc)
                    default: MovieLaterPage(stage: doc.stage)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .mgSheet("movie-cost-gate", item: $doc.pendingGate) { gate in
            CostGateSheet(gate: gate, spent: doc.movie.costSpent, budget: doc.movie.budget)
        }
        .mgTestAnchor("movie-view")
    }
}

// MARK: stage rail

private struct MovieStageRail: View {
    @Bindable var doc: MovieDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("STAGES").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
                .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
            ForEach(MovieStage.allCases) { stage in
                StageRow(stage: stage, selected: doc.stage == stage, approved: doc.isApproved(stage),
                         unlocked: doc.isUnlocked(stage) && stage.isAvailable,
                         later: !stage.isAvailable,
                         sequences: stage.isPerSequence && doc.movie.sequences.count > 1
                            ? doc.movie.sequences.map { doc.movie.isApproved(stage, in: $0.id) } : []) { doc.stage = stage }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                summaryLine("film", "\(doc.movie.shots.count) shots · \(MovieFormat.time(doc.movie.runtime))")
                if doc.movie.sequences.count > 1 {
                    summaryLine("square.stack", "\(doc.movie.sequences.count) sequences")
                }
                summaryLine("target", "aim \(MovieFormat.time(Double(doc.movie.targetSeconds)))")
                summaryLine("dollarsign.circle", "spent \(CostEstimate.format(doc.movie.costSpent))"
                            + (doc.movie.budget.map { " of \(CostEstimate.format($0))" } ?? ""))
                    .foregroundStyle(doc.movie.wouldExceedBudget(0) ? MG.warning : MG.secondaryLabel)
                    .mgHelp("What this movie's GPU work has cost so far, from the servers' figures"
                            + (doc.movie.budget == nil ? "" : ", and its budget"))
            }
            .padding(12)
        }
    }

    private func summaryLine(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.mgFootnote).labelStyle(.titleAndIcon).foregroundStyle(MG.secondaryLabel)
    }
}

private struct StageRow: View {
    let stage: MovieStage
    let selected: Bool
    let approved: Bool
    let unlocked: Bool
    let later: Bool
    /// A per-sequence stage in a film of several: whether each sequence has it approved (a dot each).
    var sequences: [Bool] = []
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: stage.symbol).frame(width: 18)
                    .foregroundStyle(selected ? MG.accent : unlocked ? MG.label : MG.tertiaryLabel)
                Text(stage.title).foregroundStyle(unlocked ? MG.label : MG.tertiaryLabel)
                Spacer(minLength: 4)
                if !sequences.isEmpty {
                    HStack(spacing: 2) {
                        ForEach(Array(sequences.prefix(12).enumerated()), id: \.offset) { _, done in
                            Circle().fill(done ? MG.success : MG.tertiaryLabel.opacity(0.5)).frame(width: 4, height: 4)
                        }
                    }
                    .mgHelp("\(sequences.filter { $0 }.count) of \(sequences.count) sequences approved")
                }
                if approved {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.success)
                } else if later {
                    Text("soon").font(.mg(size: 9.5, weight: .medium)).foregroundStyle(MG.tertiaryLabel)
                } else if !unlocked {
                    Image(systemName: "lock").font(.mg(size: 10)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            .font(.mgBody)
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: MGRadius.sm, style: .continuous)
                .fill(selected ? MG.accent.opacity(0.15) : hover && unlocked ? MG.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!unlocked)
        .onHover { hover = $0 }
        .padding(.horizontal, 6)
        .mgHelp(later ? "\(stage.title) comes in a later update"
                : unlocked ? stage.title : "Approve the stage before this one first")
        .mgTestAnchor("movie-stage-\(stage.rawValue)")
    }
}

// MARK: bars

/// Above a per-sequence page of a film in several sequences: which one the page shows and makes (or all of them),
/// each with how far it got.
private struct MovieSequenceBar: View {
    @Bindable var doc: MovieDocument

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.stack").foregroundStyle(MG.secondaryLabel)
            MGPicker(selection: Binding(get: { doc.sequence }, set: { doc.show(sequence: $0) }),
                     options: [(nil, "Whole film (all \(doc.movie.sequences.count))")]
                        + doc.movie.sequences.enumerated().map { i, q in
                            (Optional(q.id), "\(i + 1). \(q.title.isEmpty ? q.id : q.title) · act \(q.act)")
                        },
                     maxWidth: 360)
                .frame(width: 360, alignment: .leading)
                .mgTestAnchor("movie-sequence-picker")
            let shots = doc.scopeShots
            Text("\(shots.count) shots · \(MovieFormat.time(shots.reduce(0) { $0 + $1.duration }))")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            if let s = doc.sequence {
                Text(doc.movie.isApproved(doc.stage, in: s) ? "\(doc.stage.title) approved"
                     : "at \(doc.movie.currentStage(in: s).title)")
                    .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(MG.groupedBackground)
        .overlay(alignment: .bottom) { MGDivider() }
    }
}

private struct MovieJobBar: View {
    let job: MovieJob
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            MGSpinner()
            VStack(alignment: .leading, spacing: 2) {
                Text(job.title).font(.mgHeadline)
                ForEach(Array(job.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                }
            }
            if let p = job.progress { MGProgress(value: p).frame(width: 160) }
            Spacer()
            Button("Stop", action: stop).buttonStyle(.mg(.bordered)).mgHelp("Stop and keep what's done so far")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(MG.accent.opacity(0.08))
        .overlay(alignment: .bottom) { MGDivider() }
        .mgTestAnchor("movie-job")
    }
}

private struct MovieErrorBar: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MG.warning)
            Text(message).font(.mgCallout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.mg(.icon)).mgHelp("Dismiss")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(MG.warning.opacity(0.10))
        .overlay(alignment: .bottom) { MGDivider() }
        .mgTestAnchor("movie-error")
    }
}

// MARK: pages shared bits

/// A stage page: a scrolling column with the stage's title and actions on top.
struct MoviePage<Actions: View, Content: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.mgTitle2)
                    Text(subtitle).font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                HStack(spacing: 8) { actions }
            }
            .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 14)
            MGDivider()
            ScrollViewReader { proxy in
                ScrollView {
                    content
                        .padding(.horizontal, 24).padding(.vertical, 18)
                        .frame(maxWidth: 1100, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // The Studio agent's pointer is going to a card below the fold: bring it into view first.
                .onChange(of: model.studio.scrollRequest?.id) { _, _ in
                    guard let target = model.studio.scrollRequest?.target else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .center) }
                }
            }
        }
    }
}

enum MovieFormat {
    /// "1:05", "0:08", "1:02:05".
    static func time(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    static func seconds(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s)) s" : String(format: "%.1f s", s)
    }
}

/// A labelled field on a stage page.
struct MovieField<Content: View>: View {
    let label: String
    var hint: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(label).font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
                if let hint { Text(hint).font(.mgFootnote).foregroundStyle(MG.tertiaryLabel) }
            }
            content
        }
    }
}

private struct MovieLaterPage: View {
    let stage: MovieStage
    var body: some View {
        MGEmptyState(symbol: stage.symbol, title: "\(stage.title) is coming next",
                     message: "This stage is part of a later Movie Studio update. Everything you approve now carries over.")
    }
}

// MARK: cost gate

/// What a stage will spend, before it runs: Cancel, or Run for the estimated amount.
struct CostGateSheet: View {
    let gate: CostGate
    /// The movie's spend so far and its budget, to warn when the run would pass it.
    var spent: Double = 0
    var budget: Double? = nil
    @Environment(\.mgDismiss) private var dismiss

    var body: some View {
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
struct CostGateContent: View {
    let gate: CostGate
    var spent: Double = 0
    var budget: Double? = nil
    let onCancel: () -> Void
    /// Run, with the chosen plan's `parallel` (nil: the estimate has no plans to pick from).
    let onRun: (Int?) -> Void
    /// Return / Esc press Run / Cancel (a sheet); off in a card, where Return sends the message being typed.
    var keyboard = true
    var runAnchor = "movie-gate-run"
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

    var body: some View {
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
