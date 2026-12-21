import AIStudioAppCore
import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import CharacterCore
import Foundation
import MetalGraphicsLib
import MGChat
import MGStudios
import MovieCore
import Observation
import PromptStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the Studio panel's tree (MGStudios' `StudioPanelStore`) in step with the agent, on main
/// (docs/metalgraphics-migration-plan.md, phase 5.10): the header, the pill, the plan card, the prompt card and the
/// gate bar. The agent's chat is mirrored by the app's `ChatBridge` like any other chat, as a chat on a surface of
/// its own (`attach`, `attachView`), so its anchors are read through the panel's view. What the panel asks
/// (`studio:<action>`) comes back to `perform`.
@MainActor
package final class StudioPanelBridge {
    package static var current: StudioPanelBridge?
    private weak var app: AppModel?
    package let store: StudioPanelStore
    private var pending = false
    /// The chat the panel's surface shows (attached to `ChatBridge`).
    private var attached: ChatDocument?
    /// Card state the agent doesn't keep: which tasks are open, the plan folded, Change…'s field, the prompt card.
    private var openTasks: Set<String> = []
    private var planFolded = false
    private var planChanging = false
    private var promptFolded = true
    private var taskStarts: [String: Date] = [:]
    /// Running tasks' clocks and the prompt records (plain classes) move on once a second while the agent works.
    private var ticker: Timer?

    @discardableResult package static func ensure(model: AppModel) -> StudioPanelBridge {
        if let current { return current }
        let bridge = StudioPanelBridge(model: model)
        current = bridge
        return bridge
    }

    init(model: AppModel, store: StudioPanelStore = .shared) {
        self.app = model
        self.store = store
        _ = ChatBridge.ensure(model: model)
        StudioPanelView.registerParts(store, chats: .shared)
    }

    private var studio: StudioController? { self.app?.studioAgent }

    // MARK: The panel's chat

    /// The panel came up: its chat is mirrored, and the model list read (a new conversation takes the default model).
    func panelShown() {
        self.attachChat()
        guard let app else { return }
        Task { @MainActor [weak app] in
            guard let app else { return }
            await app.llm.refreshAll()
            if let chat = app.studioAgent.chat, chat.modelKey == nil, chat.transcript.turns.isEmpty, let k = app.defaultChatModel {
                chat.transcript.serverID = k.serverID
                chat.transcript.modelID = k.modelID
            }
        }
    }

    /// The panel closed: its chat is no longer mirrored.
    func panelClosed() {
        if let old = self.attached { ChatBridge.current?.detach(old) }
        self.attached = nil
    }

    private func attachChat() {
        guard let studio, let doc = studio.chat else { return }
        if self.attached !== doc {
            if let old = self.attached { ChatBridge.current?.detach(old) }
            self.attached = doc
            ChatBridge.current?.attach(doc)
        }
        if let view = studio.panel.treeView { ChatBridge.current?.attachView(view, chat: doc) }
        self.mirror()
    }

    // MARK: The mirror

    func scheduleMirror() {
        guard !self.pending else { return }
        self.pending = true
        DispatchQueue.main.async {
            self.pending = false
            self.mirror()
        }
    }

    package func mirror() {
        guard let studio else { return }
        let m = self.store.model
        withObservationTracking {
            self.write(studio, m)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        // A new conversation (New, or one opened from Sessions) while the panel is up: its surface follows.
        if studio.panelShown, let doc = studio.chat, doc !== self.attached { self.attachChat() }
        self.updateTicker(studio)
    }

    private func write(_ studio: StudioController, _ m: StudioPanelModel) {
        let chat = studio.chat
        put(m, \.chatID, studio.panelShown ? chat?.id.uuidString ?? "" : "")
        put(m, \.folded, studio.folded)
        put(m, \.paceTitle, studio.pace.title)
        var menu: [ChatMenuEntry] = StudioPace.allCases.map { .item($0.title, "studio:pace:" + $0.rawValue, checked: studio.pace == $0) }
        menu += [.separator, .header(studio.pace.detail), .separator, .item("Wander when idle", "studio:wander", checked: studio.wanders)]
        put(m, \.paceMenu, menu)
        let streaming = chat?.isStreaming == true
        put(m, \.streaming, streaming)
        put(m, \.canNew, !streaming && chat?.transcript.turns.isEmpty == false)
        let architect = studio.cursor(.architect)
        put(m, \.state, streaming ? (studio.gate.isPaused ? "paused" : architect.waiting != nil ? "waiting" : "working") : "idle")
        put(m, \.modelNote, chat.map { studio.modelNote($0) } ?? "")
        put(m, \.pill, studio.pillLine)
        put(m, \.gate, self.gate(studio))
        put(m, \.plan, self.plan(studio))
        put(m, \.prompt, self.prompt(studio))
    }

    private func gate(_ studio: StudioController) -> StudioGateData {
        var g = StudioGateData()
        if let waiting = studio.waitingOnUser {
            g.kind = "waiting"
            g.text = waiting
            return g
        }
        switch studio.gate.state {
        case .running: break
        case .pausedByUser:
            g.kind = "paused"
            g.text = "Paused because you used the window"
        case .awaitingNext(let doing):
            g.kind = "next"
            let more = studio.gate.queue.count - 1
            g.text = "Next: " + doing + (more > 0 ? " (+\(more) waiting)" : "")
        }
        return g
    }

    private func plan(_ studio: StudioController) -> StudioPlanData {
        var p = StudioPlanData()
        let waiting = studio.pendingPlan != nil
        guard let plan = studio.pendingPlan?.plan ?? studio.plan else { return p }
        p.shown = true
        p.waiting = waiting
        p.estimate = plan.estimate > 0 ? String(format: "≈ $%.2f", plan.estimate) : ""
        p.progress = "\(plan.tasks.filter { $0.status == .done }.count)/\(plan.tasks.count)"
        p.folded = self.planFolded
        p.changing = waiting && self.planChanging
        let now = Date()
        p.tasks = plan.tasks.map { t in
            let actor = StudioActor.worker(t.worker)
            var d = StudioTaskData(id: t.id, actor: actor.number, worker: actor.label, title: t.title)
            d.status = t.status.rawValue
            if t.status == .running, studio.cursor(actor).waiting != nil { d.status = "needsYou" }
            if waiting {
                var parts: [String] = []
                if !t.paid.isEmpty { parts.append("Paid: " + t.paid.joined(separator: ", ") + (t.estimate.map { String(format: " (≈ $%.2f)", $0) } ?? "")) }
                if !t.dependsOn.isEmpty { parts.append("After " + t.dependsOn.joined(separator: ", ")) }
                if t.kind == .review { parts.insert("Review", at: 0) }
                d.detail = parts.joined(separator: " · ")
            }
            if t.spent > 0 { d.spent = String(format: "$%.2f", t.spent) }
            if t.status == .running {
                let start = self.taskStarts[t.id] ?? now
                self.taskStarts[t.id] = start
                let s = Int(now.timeIntervalSince(start))
                d.clock = String(format: "%d:%02d", s / 60, s % 60)
            } else {
                self.taskStarts[t.id] = nil
            }
            d.open = self.openTasks.contains(t.id)
            d.steps = (studio.workerSteps[t.id] ?? []).map { s in
                StudioTaskStep(id: s.id, title: s.title, status: s.status, revisits: studio.revisits[s.id] != nil)
            }
            return d
        }
        return p
    }

    private func prompt(_ studio: StudioController) -> StudioPromptData {
        var p = StudioPromptData()
        let runs = studio.promptRuns.filter { !$0.record.checklist.isEmpty || !$0.record.tries.isEmpty }
        guard !runs.isEmpty else { return p }
        p.shown = true
        p.folded = self.promptFolded
        let spent = runs.reduce(0) { $0 + $1.record.gpuUSD }
        p.spent = spent > 0 ? CostEstimate.format(spent) : ""
        p.titled = runs.count > 1 || runs.contains { !$0.actor.isArchitect }
        p.lines = runs.map { run in
            let r = run.record
            return StudioPromptLine(actor: run.actor.number, label: run.actor.label, status: r.status.isEmpty ? "Checklist set" : r.status,
                                    passed: r.verdicts.contains { $0.pass }, tries: "\(r.tries.count) \(r.tries.count == 1 ? "try" : "tries")")
        }
        // Each actor's run card (5.9's), as the prompt chat's bar fills its own.
        for run in runs {
            let r = run.record
            let engine = self.store.engine(run.actor.number)
            let s = PromptChatState(checklist: r.checklist, tries: r.tries, verdicts: r.verdicts, gpuUSD: r.gpuUSD, llmUSD: r.llmUSD)
            let card = engine.run
            put(card, \.running, studio.isWorking && !r.status.isEmpty)
            put(card, \.status, r.status.isEmpty ? (r.tries.isEmpty ? "Waiting" : "Done") : r.status)
            put(card, \.spent, "Spent \(CostEstimate.format(r.gpuUSD + r.llmUSD))")
            put(card, \.spentHelp, "Drafts \(CostEstimate.format(r.gpuUSD)) on the GPU, \(CostEstimate.format(r.llmUSD)) for the language model")
            put(card, \.hasChecklist, !r.checklist.isEmpty)
            engine.setChecklist(r.checklist, width: 320)
            PromptEngineFill.tries(engine, s) { _ in [EngineTryButton(title: "Copy Prompt")] }
            engine.setActions(perform: { [weak self] action in self?.promptAction(action, tries: r.tries) })
        }
        return p
    }

    private func promptAction(_ action: PromptEngineAction, tries: [EngineTry]) {
        func attempt(_ id: String) -> EngineTry? { tries.first { "try:\($0.n)" == id } }
        switch action {
        case .openTry(let id):
            guard let t = attempt(id) else { return }
            ChatBridge.current?.openViewer([URL(fileURLWithPath: t.file)], index: 0, titles: ["Try \(t.n)"])
        case .tryAction(let id, "Copy Prompt"):
            guard let t = attempt(id) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t.prompt, forType: .string)
        default:
            break
        }
    }

    private func updateTicker(_ studio: StudioController) {
        let needed = studio.isWorking
        if needed, self.ticker == nil {
            self.ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let studio = self.studio else { return }
                    self.mirror()
                    if !studio.isWorking {
                        self.ticker?.invalidate()
                        self.ticker = nil
                    }
                }
            }
        }
    }

    // MARK: What the panel asks

    /// The panel's actions, by name (the chat surface's `studio:<name>`, and the `studio.*` commands).
    @discardableResult package func perform(_ name: String) -> Bool {
        guard let app, let studio else { return false }
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        defer { self.scheduleMirror() }
        switch parts.first ?? "" {
        case "pace":
            guard let pace = StudioPace(rawValue: arg) else { return false }
            studio.pace = pace
        case "wander": studio.wanders.toggle()
        case "new":
            guard let chat = studio.chat, !chat.isStreaming, !chat.transcript.turns.isEmpty else { return false }
            app.newStudioConversation()
        case "fold":
            guard !studio.folded else { return false }
            studio.setFolded(true)
        case "unfold":
            guard studio.folded else { return false }
            studio.setFolded(false)
        case "close":
            guard studio.panelShown else { return false }
            app.closeStudioAgent()
        case "resume":
            guard studio.gate.state == .pausedByUser else { return false }
            studio.gate.resume()
        case "stop":
            guard let chat = studio.chat, chat.isStreaming else { return false }
            app.chatsModel.stopReply(chat)
        case "next", "skip":
            guard case .awaitingNext = studio.gate.state else { return false }
            if parts[0] == "next" { studio.gate.next() } else { studio.gate.skip() }
        case "plan":
            switch arg {
            case "approve", "reject":
                guard studio.pendingPlan != nil else { return false }
                self.planChanging = false
                studio.answerPlan(arg == "approve" ? .approved : .rejected)
            case "change":
                guard studio.pendingPlan != nil else { return false }
                self.planChanging.toggle()
            case "send":
                let note = self.store.model.planNote.trimmingCharacters(in: .whitespacesAndNewlines)
                guard studio.pendingPlan != nil, !note.isEmpty else { return false }
                studio.answerPlan(.change(note))
                self.store.model.planNote = ""
                self.planChanging = false
            case "fold":
                guard studio.plan != nil, studio.pendingPlan == nil else { return false }
                self.planFolded.toggle()
            default: return false
            }
        case "task":
            guard studio.plan?.task(arg) != nil || studio.pendingPlan?.plan.task(arg) != nil else { return false }
            if self.openTasks.contains(arg) { self.openTasks.remove(arg) } else { self.openTasks.insert(arg) }
        case "prompt":
            guard arg == "fold" else { return false }
            self.promptFolded.toggle()
        case "revisit":
            guard studio.revisits[arg] != nil else { return false }
            studio.revisit(arg)
        case "revert":
            guard studio.reverts[arg] != nil, !studio.reverted.contains(arg), studio.chat?.isStreaming != true else { return false }
            studio.revert(arg)
        default:
            return false
        }
        return true
    }

    /// Whether a task row is open, the plan folded, Change…'s field up and the prompt card folded (for `studio.inspect`).
    package var cardState: (openTasks: [String], planFolded: Bool, planChanging: Bool, promptFolded: Bool) {
        (self.openTasks.sorted(), self.planFolded, self.planChanging, self.promptFolded)
    }
}
