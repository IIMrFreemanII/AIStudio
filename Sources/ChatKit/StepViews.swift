import Agent
import LLMClient
import MGDesign
import SwiftUI

/// A step's status at the start of its line: a spinner while it runs, a dot after (green done, red failed, a ring
/// when it wasn't allowed).
struct StepDot: View {
    let status: String

    var body: some View {
        switch status {
        case "running": MGSpinner().controlSize(.mini)
        case "done": Circle().fill(MG.success).frame(width: 7, height: 7)
        case "denied": Circle().strokeBorder(MG.secondaryLabel, lineWidth: 1.2).frame(width: 7, height: 7)
        default: Circle().fill(MG.destructive).frame(width: 7, height: 7)
        }
    }
}

/// The short line under a step: "↳ 120 lines".
struct StepResultLine: View {
    let text: String
    var tint: Color = MG.secondaryLabel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 9, weight: .medium)).foregroundStyle(MG.tertiaryLabel)
            Text(text).font(.mgFootnote).foregroundStyle(tint).lineLimit(2).truncationMode(.tail)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Back-to-back look calls as one line ("Read 3 files, searched 2 patterns"); a click opens their step rows (and the
/// thinking of the replies they came in).
struct LookGroupRow: View {
    let doc: ChatDocument
    let info: LookGroupInfo
    let results: [String: ChatTurn]
    @State private var hovering = false

    var body: some View {
        let open = doc.transcript.showAllSteps == true || doc.openRuns.contains(info.key)
        let running = info.calls.contains { doc.toolStatus(results[$0.id]) == "running" }
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { doc.toggleOpen(info.key) }
            } label: {
                HStack(spacing: 8) {
                    StepDot(status: running ? "running" : "done").frame(width: 14)
                    Text(StepSummary.lookGroup(names: info.calls.map(\.name)))
                        .font(.mgCallout).foregroundStyle(MG.label).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(MG.tertiaryLabel).rotationEffect(.degrees(open ? 90 : 0))
                        .opacity(hovering || open ? 1 : 0.001)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .mgHelp(open ? "Hide these steps" : "Show each step")
            if open {
                let ids = Set(info.calls.map(\.id))
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(info.turns, id: \.id) { t in
                        // The first reply's thinking has its own row above the group.
                        if t.id != info.turns.first?.id, let r = t.reasoning, !r.isEmpty {
                            ThinkingDisclosure(doc: doc, turnID: t.id, text: r, seconds: t.thinkingSeconds, live: false)
                        }
                        ForEach(t.toolCalls.filter { ids.contains($0.id) }, id: \.id) { call in
                            ToolCard(doc: doc, call: call, result: results[call.id])
                        }
                    }
                }
                .padding(.leading, 22)
            }
        }
        .mgTestAnchor("look-group:\(info.key)")
    }
}

/// Under the newest step while the agent works, as in Claude Code: a spinner, what it's doing now ("Running swift
/// test", "Waiting for a GPU"), how long the run has taken, and its to-do list.
struct AgentStatusLine: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    let shown: [ChatTurn]
    let results: [String: ChatTurn]

    var body: some View {
        let (activity, onYou) = Self.activity(doc: doc, shown: shown, results: results)
        let started = Self.runStart(shown) ?? doc.requestStarted
        VStack(alignment: .leading, spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                HStack(spacing: 8) {
                    Group {
                        if onYou { Image(systemName: "hand.raised.fill").foregroundStyle(MG.warning) }
                        else { MGSpinner().controlSize(.small) }
                    }
                    .frame(width: 14)
                    Text(activity + "…").font(.mgCallout).foregroundStyle(MG.label).lineLimit(1).truncationMode(.tail)
                        .mgTestAnchor("status-activity")
                    if let started {
                        Text(StepClock.clock(ctx.date.timeIntervalSince(started)))
                            .font(.mgFootnote).monospacedDigit().foregroundStyle(MG.secondaryLabel)
                    }
                    Spacer(minLength: 0)
                }
            }
            // A start moved to another GPU because its own didn't come (see LLMGPUFallback).
            if let key = doc.modelKey, let note = model.llm.gpuNotes[key] {
                Label(note, systemImage: "arrow.triangle.swap").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 22)
            }
            // This run's list only (an earlier run's finished list isn't what it's doing now).
            let todos = doc.liveTodos ?? (doc.transcript.todoListIsCurrent ? doc.transcript.todoList : [])
            if !todos.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                        TodoRow(todo: t, live: true,
                                started: doc.todoStepStarted?.content == t.content ? doc.todoStepStarted?.at : nil)
                    }
                }
                .padding(.leading, 22)
                .mgTestAnchor("status-todos")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .mgTestAnchor("status-line")
    }

    /// When the run began: its first reply (after your last message).
    static func runStart(_ shown: [ChatTurn]) -> Date? {
        var first: Date?
        for t in shown.reversed() {
            guard t.role == .assistant else { break }
            first = t.date
        }
        return first
    }

    /// What the agent is doing now, and whether that's waiting on you.
    static func activity(doc: ChatDocument, shown: [ChatTurn], results: [String: ChatTurn]) -> (String, Bool) {
        if doc.permission != nil { return ("Waiting for your permission", true) }
        if doc.question != nil { return ("Waiting for your answer", true) }
        if doc.plan != nil { return ("Waiting for you to approve the plan", true) }
        // The newest call still running (a subagent, a command, a render).
        for t in shown.reversed() {
            guard t.role == .assistant else { break }
            for c in t.toolCalls.reversed() where results[c.id]?.toolStatus == "running" {
                return (StepSummary.activity(name: c.name, arguments: c.arguments), false)
            }
        }
        if let id = doc.liveTurnID, let t = shown.last, t.id == id {
            if !t.text.isEmpty { return ("Writing", false) }
            if !(t.reasoning ?? "").isEmpty { return ("Thinking", false) }
            if t.toolCalls.isEmpty, let e = doc.engine {
                // The model isn't ready yet: what it waits for (a GPU, the weights loading).
                if let p = e.progress, p < 1, e.state == "loading" { return ("\(e.phase ?? "Loading") \(Int(p * 100))%", false) }
                return (e.phase ?? (e.state == "starting" ? "Waiting for a GPU" : "Starting the model"), false)
            }
        }
        return ("Working", false)
    }
}
