import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// The Studio agent's floating panel drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.10): its
// header (the pace menu, New, Fold, Close), the folded pill, and its parts of the agent's chat, which is MGChat's
// `ChatSurface`: the plan card with its tasks, the prompt card (5.9's `PromptEngineRunView`) and the model's note
// under the chat's header, the gate bar (paused, Step pace's Next, waiting for Run) over the composer. The agent's
// bridge (StudioAgent) fills the model on main; buttons ask main through the chat's store, as the chat's own do
// (`ChatAction.invoke(chat, "studio:<action>")`).

/// Each actor's colour: the architect's is the accent, the workers' (Mint, Ember, Plum) theme hues.
public enum StudioActorStyle {
    public static func color(_ actor: Int, alpha: Float = 1) -> float4 {
        switch actor {
        case 0: .accent.withAlpha(alpha)
        case 1: .hue(.mint, alpha: alpha)
        case 2: .hue(.orange, alpha: alpha)
        default: .hue(.indigo, alpha: alpha)
        }
    }
}

/// The panel's sizes.
public enum StudioPanelMetrics {
    public static let width: Float = 380
    public static let headerOrb: Float = 20
    public static let taskOrb: Float = 18
    public static let lineOrb: Float = 14
    public static let promptCardHeight: Float = 380
}

/// One step of a worker, under its task.
public struct StudioTaskStep: Equatable, Sendable {
    public var id: String
    public var title: String
    /// "running", "done", "denied", "failed".
    public var status: String
    /// A click goes back to where it happened.
    public var revisits: Bool

    public init(id: String, title: String, status: String, revisits: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.revisits = revisits
    }
}

/// One task of the plan: its worker, title, status, time and cost, and its steps once opened.
public struct StudioTaskData: Equatable, Sendable {
    public var id: String
    public var actor: Int
    public var worker: String
    public var title: String
    /// While the plan waits: what it pays for and what it waits for.
    public var detail: String = ""
    public var spent: String = ""
    /// A running task's time ("0:42").
    public var clock: String = ""
    /// "waiting", "running", "done", "failed", "needsYou".
    public var status: String = "waiting"
    public var open: Bool = false
    public var steps: [StudioTaskStep] = []

    public init(id: String, actor: Int, worker: String, title: String) {
        self.id = id
        self.actor = actor
        self.worker = worker
        self.title = title
    }
}

/// The architect's plan at the top of the panel: waiting for Approve, Change… or Reject, or the approved checklist.
public struct StudioPlanData: Equatable, Sendable {
    public var shown: Bool = false
    public var waiting: Bool = false
    /// "≈ $0.06" ("" for none).
    public var estimate: String = ""
    /// "1/3".
    public var progress: String = ""
    public var folded: Bool = false
    /// Change…'s field is up.
    public var changing: Bool = false
    public var tasks: [StudioTaskData] = []

    public init() {}
}

/// One actor's line on the folded prompt card.
public struct StudioPromptLine: Equatable, Sendable {
    public var actor: Int
    public var label: String
    public var status: String
    public var passed: Bool
    public var tries: String

    public init(actor: Int, label: String, status: String, passed: Bool, tries: String) {
        self.actor = actor
        self.label = label
        self.status = status
        self.passed = passed
        self.tries = tries
    }
}

/// The prompt tools' work in the latest reply that used them: a line per actor, or unfolded each actor's run card.
public struct StudioPromptData: Equatable, Sendable {
    public var shown: Bool = false
    public var folded: Bool = true
    public var spent: String = ""
    public var lines: [StudioPromptLine] = []
    /// Unfolded: the actor's name over its card (when there are several, or a worker's).
    public var titled: Bool = false

    public init() {}
}

/// Over the composer: waiting for the user's Run, paused because they used the window, or Step pace's Next.
public struct StudioGateData: Equatable, Sendable {
    /// "", "waiting", "paused" or "next".
    public var kind: String = ""
    public var text: String = ""

    public init() {}
}

/// What the panel shows, written by the agent's bridge on main.
@Model
public final class StudioPanelModel {
    /// The agent's chat ("" until the panel first opens).
    public var chatID: String = ""
    public var folded: Bool = false
    public var paceTitle: String = "Watchable"
    public var paceMenu: [ChatMenuEntry] = []
    public var canNew: Bool = false
    /// The architect's state for the header's orb: "idle", "working", "waiting", "paused".
    public var state: String = "idle"
    /// What the chosen model can't do here ("" for nothing).
    public var modelNote: String = ""
    public var plan: StudioPlanData = StudioPlanData()
    /// The text typed in Change…'s field (the tree writes it).
    public var planNote: String = ""
    public var prompt: StudioPromptData = StudioPromptData()
    public var gate: StudioGateData = StudioGateData()
    /// The folded pill: what the agent does, and whether it streams (Stop shows).
    public var pill: String = "Studio Agent"
    public var streaming: Bool = false

    public init() {}
}

/// The panel's state, and each actor's prompt run card (5.9's store). Thread-safe: the panel's tree reads it on its
/// thread.
public final class StudioPanelStore: @unchecked Sendable {
    public static let shared = StudioPanelStore()
    public let model = StudioPanelModel()
    private let lock = NSLock()
    private var engines: [Int: PromptEngineStore] = [:]

    public init() {}

    /// The run card of an actor's prompt tools, made the first time it is asked for.
    public func engine(_ actor: Int) -> PromptEngineStore {
        self.lock.withLock {
            if let e = self.engines[actor] { return e }
            let e = PromptEngineStore()
            self.engines[actor] = e
            return e
        }
    }
}

/// An actor's mark in the panel: the library's glass in a disc, rimmed and dotted in the actor's colour. (The SwiftUI
/// orb's shader is not drawn: a departure, as in 4.7.)
public enum StudioOrbBadge {
    public static func make(actor: Int, size: Float, state: String = "idle") -> UIElement {
        let color = StudioActorStyle.color(actor, alpha: state == "paused" ? 0.45 : 1)
        let dot = size * (state == "working" ? 0.42 : 0.32)
        return ZStack {
            Rectangle(.clear).frame(width: size, height: size).glass(.floatingPanel, in: .circle)
            Rectangle(color).frame(width: dot, height: dot).clipShape(.circle)
        }
        .frame(width: size, height: size)
        .border(state == "waiting" ? .warning : color, width: state == "waiting" ? 2 : 1.5, in: .circle)
    }
}

/// Builds the panel's parts, with the chat's store for buttons, menus and anchors.
enum StudioPanelUI {
    static func footnote(_ text: String, _ color: float4 = .label, lines: Int? = 1) -> UIElement {
        Text(text).font(ChatUI.footnote).foregroundColor(color).lineLimit(lines)
    }

    static func button(_ title: String, _ action: String, chat: String, chats: ChatSurfaceStore, symbol: String = "",
                       style: ChatButtonSpec.Style = .bordered, help: String = "", anchor: String = "", enabled: Bool = true) -> UIElement {
        ChatUI.button(ChatButtonSpec(title, action: "studio:" + action, symbol: symbol, help: help, style: style, enabled: enabled, anchor: anchor),
                      chat: chat, store: chats)
    }

    static func statusSymbol(_ status: String) -> UIElement {
        switch status {
        case "running": return ChatUI.symbol("circle.dotted", size: 10, color: .accent)
        case "done": return ChatUI.symbol("checkmark.circle.fill", size: 10, color: .success)
        case "failed": return ChatUI.symbol("xmark.circle.fill", size: 10, color: .destructive)
        case "needsYou": return ChatUI.symbol("hourglass", size: 10, color: .warning)
        case "denied": return ChatUI.symbol("minus.circle", size: 10, color: .secondaryLabel)
        default: return Text("Waiting").font(ChatUI.footnote).foregroundColor(.tertiaryLabel)
        }
    }

    static func card(_ content: UIElement, waiting: Bool = false) -> UIElement {
        let shape = UIShape.rect(cornerRadius: Theme.current.radii.lg)
        return content
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(waiting ? .warning.withAlpha(0.08) : .card, in: shape)
            .border(.border, width: 0.5, in: shape)
            .padding(Inset(vertical: 6, horizontal: 10))
    }
}

/// A part that follows the panel's model: made again when what it shows changes. Hand-built.
public class StudioPanelPart: SingleChildElement {
    let store: StudioPanelStore
    let chats: ChatSurfaceStore
    let chat: String
    weak var context: UIContext?
    let slot = ChatSlot()

    init(store: StudioPanelStore, chats: ChatSurfaceStore, chat: String) {
        self.store = store
        self.chats = chats
        self.chat = chat
        super.init()
        self.child = self.slot
    }

    var model: StudioPanelModel { self.store.model }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.model.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.refresh(context) }

    public override func unmount(_ context: UIContext) {
        self.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    func refresh(_ context: UIContext) {}
}

/// Under the chat's header: the model's note, the plan card and the prompt card.
public final class StudioBarPart: StudioPanelPart {
    private var shown: (note: String, plan: StudioPlanData, prompt: StudioPromptData)?

    public override init(store: StudioPanelStore, chats: ChatSurfaceStore, chat: String) {
        super.init(store: store, chats: chats, chat: chat)
    }

    override func refresh(_ context: UIContext) {
        let m = self.model
        let now = (note: m.modelNote, plan: m.plan, prompt: m.prompt)
        if let s = self.shown, s.note == now.note, s.plan == now.plan, s.prompt == now.prompt { return }
        let promptChanged = self.shown.map { $0.prompt != now.prompt } ?? true
        self.shown = now
        var parts: [UIElement] = []
        if !now.note.isEmpty {
            parts.append(ChatUI.notice(ChatNotice(now.note, symbol: "info.circle", tone: .secondary))
                .padding(Inset(vertical: 6, horizontal: 12)))
        }
        if now.plan.shown { parts.append(self.planCard(now.plan)) }
        if now.prompt.shown { parts.append(promptChanged || self.promptCard == nil ? self.makePromptCard(now.prompt) : self.promptCard!) }
        self.slot.set(parts, context)
    }

    private func planCard(_ plan: StudioPlanData) -> UIElement {
        let chat = self.chat, chats = self.chats
        var head: [UIElement] = [
            StudioOrbBadge.make(actor: 0, size: StudioPanelMetrics.taskOrb, state: plan.waiting ? "waiting" : "idle"),
            Text(plan.waiting ? "Plan: waiting for you" : "Plan").font(Theme.current.typography.headline),
            Spacer(minLength: 4),
        ]
        if !plan.estimate.isEmpty {
            head.append(StudioPanelUI.footnote(plan.estimate, .secondaryLabel)
                .help("The architect's rough estimate for the plan's paid stages; each run still shows its cost sheet"))
        }
        if !plan.waiting {
            head.append(StudioPanelUI.footnote(plan.progress, .secondaryLabel))
            head.append(StudioPanelUI.button(plan.folded ? "Show the Plan's Tasks" : "Hide the Plan's Tasks", "plan:fold", chat: chat, chats: chats,
                                             symbol: plan.folded ? "chevron.down" : "chevron.up", style: .icon,
                                             help: plan.folded ? "Show the plan's tasks" : "Hide the plan's tasks"))
        }
        var column: [UIElement] = [HStack(spacing: 6) { () -> [UIElement] in head }]
        if plan.waiting || !plan.folded {
            column += plan.tasks.map { self.taskRow($0, waiting: plan.waiting) }
        }
        if plan.waiting {
            if plan.changing {
                let model = self.model
                let field = TextField("What should change?", text: Binding(get: { model.planNote }, set: { model.planNote = $0 }),
                                      prompt: "What should change?")
                    .onSubmit { [weak chats] in chats?.request(.invoke(chat, "studio:plan:send")) }
                column.append(HStack(spacing: 6) {
                    field
                    StudioPanelUI.button("Send", "plan:send", chat: chat, chats: chats, style: .prominent, help: "Send the note to the architect")
                })
            }
            column.append(HStack(spacing: 6) {
                Spacer()
                StudioPanelUI.button("Reject", "plan:reject", chat: chat, chats: chats, help: "Reject the plan", anchor: "studio-plan-reject")
                StudioPanelUI.button("Change…", "plan:change", chat: chat, chats: chats, help: "Say what should change")
                StudioPanelUI.button("Approve", "plan:approve", chat: chat, chats: chats, style: .prominent, help: "Approve the plan: the workers start",
                                     anchor: "studio-plan-approve")
            })
        }
        let card = VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in column }
        return ChatUI.anchored("studio-plan-card", chat: chat, store: chats, StudioPanelUI.card(card, waiting: plan.waiting))
    }

    private func taskRow(_ task: StudioTaskData, waiting: Bool) -> UIElement {
        let chat = self.chat, chats = self.chats
        // The dock spot: the worker's orb flies home to it.
        let orb = ChatUI.anchored("studio-task-icon:" + task.id, chat: chat, store: chats,
                                  StudioOrbBadge.make(actor: task.actor, size: StudioPanelMetrics.taskOrb,
                                                      state: task.status == "running" ? "working" : task.status == "needsYou" ? "waiting" : "idle"))
        var text: [UIElement] = [
            HStack(spacing: 6) {
                Text(task.worker).font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(StudioActorStyle.color(task.actor)).lineLimit(1)
                Text(task.title).font(ChatUI.footnote).foregroundColor(.label).lineLimit(task.open ? nil : 1)
            },
        ]
        if waiting, !task.detail.isEmpty { text.append(StudioPanelUI.footnote(task.detail, .secondaryLabel, lines: 2)) }
        var row: [UIElement] = [orb, VStack(alignment: .leading, spacing: 1) { () -> [UIElement] in text }, Spacer(minLength: 4)]
        if !task.spent.isEmpty { row.append(StudioPanelUI.footnote(task.spent, .secondaryLabel)) }
        if !task.clock.isEmpty { row.append(StudioPanelUI.footnote(task.clock, .secondaryLabel)) }
        if !(waiting && task.status == "waiting") { row.append(StudioPanelUI.statusSymbol(task.status)) }
        if !task.steps.isEmpty {
            row.append(StudioPanelUI.button(task.open ? "Hide \(task.worker)'s Steps" : "Show \(task.worker)'s Steps", "task:" + task.id,
                                            chat: chat, chats: chats, symbol: task.open ? "chevron.up" : "chevron.down", style: .icon,
                                            help: task.open ? "Hide \(task.worker)'s steps" : "Show \(task.worker)'s steps"))
        }
        var column: [UIElement] = [HStack(spacing: 7) { () -> [UIElement] in row }]
        if task.open {
            column += task.steps.map { s in
                var line: UIElement = HStack(spacing: 6) {
                    StudioPanelUI.statusSymbol(s.status == "done" ? "done" : s.status)
                    StudioPanelUI.footnote(s.title)
                    Spacer(minLength: 0)
                }
                .padding(Inset(left: 24))
                if s.revisits {
                    line = line.onTapGesture { [weak chats] in chats?.request(.invoke(chat, "studio:revisit:" + s.id)) }
                        .help("Show where this happened")
                }
                return line
            }
        }
        return VStack(alignment: .leading, spacing: 3) { () -> [UIElement] in column }.padding(Inset(vertical: 2))
    }

    private var promptCard: UIElement?

    private func makePromptCard(_ prompt: StudioPromptData) -> UIElement {
        let chat = self.chat, chats = self.chats
        var head: [UIElement] = [
            ChatUI.symbol("wand.and.stars", size: 11, color: .secondaryLabel),
            Text("Prompt drafts").font(Theme.current.typography.headline),
            Spacer(minLength: 4),
        ]
        if !prompt.spent.isEmpty { head.append(StudioPanelUI.footnote(prompt.spent, .secondaryLabel).help("Spent on drafts in this reply")) }
        head.append(StudioPanelUI.button(prompt.folded ? "Show the Checklists and Drafts" : "Hide the Checklists and Drafts", "prompt:fold",
                                         chat: chat, chats: chats, symbol: prompt.folded ? "chevron.down" : "chevron.up", style: .icon,
                                         help: prompt.folded ? "Show the checklists and drafts" : "Hide the checklists and drafts",
                                         anchor: "studio-prompt-card-fold"))
        var column: [UIElement] = [HStack(spacing: 6) { () -> [UIElement] in head }]
        if prompt.folded {
            column += prompt.lines.map { line in
                HStack(spacing: 6) {
                    StudioOrbBadge.make(actor: line.actor, size: StudioPanelMetrics.lineOrb)
                    StudioPanelUI.footnote(line.label, .secondaryLabel)
                    StudioPanelUI.footnote(line.status)
                    Spacer(minLength: 4)
                    if line.passed { ChatUI.symbol("checkmark.circle.fill", size: 10, color: .success) }
                    StudioPanelUI.footnote(line.tries, .secondaryLabel)
                }
            }
        } else {
            let store = self.store
            let runs = VStack(alignment: .leading, spacing: 12) { () -> [UIElement] in
                prompt.lines.flatMap { line -> [UIElement] in
                    var out: [UIElement] = []
                    if prompt.titled { out.append(Text(line.label).font(ChatUI.callout).foregroundColor(.secondaryLabel)) }
                    out.append(PromptEngineRunView(store: store.engine(line.actor)))
                    return out
                }
            }
            column.append(ScrollView { runs }.frame(maxHeight: StudioPanelMetrics.promptCardHeight))
        }
        let card = StudioPanelUI.card(VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in column })
        let element = ChatUI.anchored("studio-prompt-card", chat: chat, store: chats, card)
        self.promptCard = element
        return element
    }
}

/// Over the composer: paused (you used the window), Step pace's Next, or waiting for your Run.
public final class StudioGatePart: StudioPanelPart {
    private var shown: StudioGateData?

    public override init(store: StudioPanelStore, chats: ChatSurfaceStore, chat: String) {
        super.init(store: store, chats: chats, chat: chat)
    }

    override func refresh(_ context: UIContext) {
        let gate = self.model.gate
        guard gate != self.shown else { return }
        self.shown = gate
        guard !gate.kind.isEmpty else {
            self.slot.set([], context)
            return
        }
        let chat = self.chat, chats = self.chats
        let tint: float4 = gate.kind == "waiting" ? .warning : .accent
        var row: [UIElement] = [
            ChatUI.symbol(gate.kind == "waiting" ? "hourglass" : gate.kind == "paused" ? "pause.circle.fill" : "forward.frame", size: 12, color: tint),
            StudioPanelUI.footnote(gate.text, .label, lines: 2),
            Spacer(minLength: 4),
        ]
        switch gate.kind {
        case "paused":
            row.append(StudioPanelUI.button("Resume", "resume", chat: chat, chats: chats, style: .prominent, help: "Let the agent go on",
                                            anchor: "studio-resume"))
            row.append(StudioPanelUI.button("Stop", "stop", chat: chat, chats: chats, help: "Stop the agent's reply"))
        case "next":
            row.append(StudioPanelUI.button("Next", "next", chat: chat, chats: chats, style: .prominent, help: "Do the next action",
                                            anchor: "studio-next"))
            row.append(StudioPanelUI.button("Skip", "skip", chat: chat, chats: chats, help: "Skip this action"))
        default:
            break
        }
        self.slot.set([
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 8) { () -> [UIElement] in row }
                    .padding(Inset(vertical: 8, horizontal: 12))
            }
            .frame(maxWidth: .infinity)
            .background(tint.withAlpha(0.10)),
        ], context)
    }
}

/// The header: the agent's orb, "Studio Agent", the pace menu, New, Fold and Close; folded, the pill instead.
public final class StudioHeaderPart: StudioPanelPart {
    private struct Shown: Equatable {
        var folded: Bool
        var pace: String
        var menu: [ChatMenuEntry]
        var canNew: Bool
        var state: String
        var pill: String
        var streaming: Bool
        var gate: String
    }
    private var shown: Shown?

    public override init(store: StudioPanelStore, chats: ChatSurfaceStore, chat: String) {
        super.init(store: store, chats: chats, chat: chat)
    }

    override func refresh(_ context: UIContext) {
        let m = self.model
        let now = Shown(folded: m.folded, pace: m.paceTitle, menu: m.paceMenu, canNew: m.canNew, state: m.state, pill: m.pill,
                        streaming: m.streaming, gate: m.gate.kind)
        guard now != self.shown else { return }
        self.shown = now
        let chat = self.chat, chats = self.chats
        let orb = ChatUI.anchored("studio-header-icon", chat: chat, store: chats,
                                  StudioOrbBadge.make(actor: 0, size: StudioPanelMetrics.headerOrb, state: now.state))
        let row: UIElement
        if now.folded {
            var items: [UIElement] = [orb, StudioPanelUI.footnote(now.pill), Spacer(minLength: 4)]
            if now.gate == "paused" { items.append(StudioPanelUI.button("Resume", "resume", chat: chat, chats: chats, help: "Let the agent go on")) }
            if now.gate == "next" { items.append(StudioPanelUI.button("Next", "next", chat: chat, chats: chats, help: "Do the next action")) }
            if now.streaming {
                items.append(StudioPanelUI.button("Stop", "stop", chat: chat, chats: chats, symbol: "stop.fill", style: .icon, help: "Stop the agent"))
            }
            items.append(StudioPanelUI.button("Unfold", "unfold", chat: chat, chats: chats, symbol: "rectangle.expand.vertical", style: .icon,
                                              help: "Show the whole panel", anchor: "studio-unfold"))
            row = HStack(spacing: 8) { () -> [UIElement] in items }
        } else {
            row = HStack(spacing: 6) {
                orb
                Text("Studio Agent").font(Theme.current.typography.headline).lineLimit(1)
                Spacer(minLength: 4)
                ChatUI.anchored("studio-pace", chat: chat, store: chats,
                                ChatUI.menu(now.pace, now.menu, chat: chat, store: chats, help: "How fast the agent's actions play out in the window"))
                StudioPanelUI.button("New Conversation", "new", chat: chat, chats: chats, symbol: "square.and.pencil", style: .icon,
                                     help: "Start a new conversation (this one stays in Sessions)", enabled: now.canNew)
                StudioPanelUI.button("Fold", "fold", chat: chat, chats: chats, symbol: "rectangle.compress.vertical", style: .icon,
                                     help: "Fold the panel to a small bar", anchor: "studio-fold")
                Button(action: { [weak chats] in chats?.request(.invoke(chat, "studio:close")) }) { Image(icon: .xmark).frame(width: 22, height: 22) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Close")
                    .help("Close the panel (⌥⌘A opens it again; a reply in progress stops)")
            }
        }
        self.slot.set([WindowToolbar { row }], context)
    }
}

/// The whole panel: the header (or the pill), then the agent's chat with its parts. It follows the model's chat.
public final class StudioPanelView: SingleChildElement {
    let store: StudioPanelStore
    let chats: ChatSurfaceStore
    private let slot = ChatSlot()
    private weak var context: UIContext?
    private var shown: (chat: String, folded: Bool)?

    public init(store: StudioPanelStore = .shared, chats: ChatSurfaceStore = .shared) {
        self.store = store
        self.chats = chats
        super.init()
        self.child = self.slot.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        self.rebuild(nil)
    }

    /// Registers the panel's parts of a chat on the chat's store: `ChatSurfaceModel.barPart`/`gatePart` name them.
    public static func registerParts(_ store: StudioPanelStore = .shared, chats: ChatSurfaceStore = .shared) {
        chats.setPart("studio-bar") { [weak chats] chat in chats.map { StudioBarPart(store: store, chats: $0, chat: chat) } }
        chats.setPart("studio-gate") { [weak chats] chat in chats.map { StudioGatePart(store: store, chats: $0, chat: chat) } }
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.store.model.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.rebuild(context) }

    public override func unmount(_ context: UIContext) {
        self.store.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.rebuild(context)
    }

    private var surface: ChatSurface?

    private func rebuild(_ context: UIContext?) {
        let m = self.store.model
        let now = (chat: m.chatID, folded: m.folded)
        if let s = self.shown, s.chat == now.chat, s.folded == now.folded { return }
        self.shown = now
        guard !now.chat.isEmpty else {
            self.slot.set([], context)
            return
        }
        let header = StudioHeaderPart(store: self.store, chats: self.chats, chat: now.chat)
        if now.folded {
            self.slot.set([header], context)
            return
        }
        if self.surface?.chat.id != now.chat {
            self.surface = ChatSurface(chat: self.chats.chat(now.chat), store: self.chats, compact: true)
        }
        self.slot.set([
            VStack(spacing: 0) {
                header
                self.surface!.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity),
        ], context)
    }
}
