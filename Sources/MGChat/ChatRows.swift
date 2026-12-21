import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// A transcript row: it follows its item, made again when what it shows changes shape, updated in place when only the
/// text does (a reply streaming in). Hand-built: the rows are made by the transcript's `onCreate`.
class ChatRowView: SingleChildElement {
    let item: ChatRowItem
    let chat: String
    let store: ChatSurfaceStore
    private(set) var shown: ChatRowData
    private let slot = ChatSlot()
    weak var context: UIContext?

    init(item: ChatRowItem, chat: String, store: ChatSurfaceStore) {
        self.item = item
        self.chat = chat
        self.store = store
        self.shown = item.data
        super.init()
        self.child = self.slot
        self.slot.set([self.wrapped(self.shown)], nil)
    }

    private func wrapped(_ data: ChatRowData) -> UIElement {
        var element = self.make(data)
        if data.highlighted {
            element = element.padding(6).background(.accent.withAlpha(0.10), in: .rect(cornerRadius: Theme.current.radii.lg))
        }
        if !data.anchor.isEmpty { element = ChatUI.anchored(data.anchor, chat: self.chat, store: self.store, element) }
        return data.gap > 0 ? element.padding(Inset(top: data.gap)) : element
    }

    override func mount(_ context: UIContext) {
        self.context = context
        self.item.__observers(named: "*").add(self, token: 0)
    }

    override func onMount(_ context: UIContext) {
        self.configure(self.shown, context)
        self.refresh(context)
    }

    override func unmount(_ context: UIContext) {
        self.item.__observers(named: "*").remove(self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    func refresh(_ context: UIContext) {
        let data = self.item.data
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        if old.gap == data.gap, old.highlighted == data.highlighted, old.anchor == data.anchor, self.update(from: old, to: data, context) {
            return
        }
        self.slot.set([self.wrapped(data)], context)
        self.configure(data, context)
    }

    /// The row's content for `data`.
    func make(_ data: ChatRowData) -> UIElement { EmptyElement() }
    /// What needs the context once made (setters of library elements).
    func configure(_ data: ChatRowData, _ context: UIContext) {}
    /// Changes in place; false makes the row again.
    func update(from old: ChatRowData, to new: ChatRowData, _ context: UIContext) -> Bool { false }

    func ask(_ action: String) {
        guard !action.isEmpty else { return }
        self.store.request(.invoke(self.chat, action))
    }

    /// The row for an item, by its kind (and a step's tool).
    static func make(_ item: ChatRowItem, chat: String, store: ChatSurfaceStore) -> UIElement {
        let data = item.data
        switch data.kind {
        case .user: return UserRowView(item: item, chat: chat, store: store)
        case .reply: return ReplyRowView(item: item, chat: chat, store: store)
        case .step:
            switch data.name {
            case "ask_user": return QuestionRowView(item: item, chat: chat, store: store)
            case "exit_plan": return PlanRowView(item: item, chat: chat, store: store)
            case "todo_write": return TodoRowView(item: item, chat: chat, store: store)
            default: return StepRowView(item: item, chat: chat, store: store)
            }
        case .widget: return WidgetRowView(item: item, chat: chat, store: store)
        case .looks: return LooksRowView(item: item, chat: chat, store: store)
        case .foot: return FootRowView(item: item, chat: chat, store: store)
        case .event: return EventRowView(item: item, chat: chat, store: store)
        case .summary: return SummaryRowView(item: item, chat: chat, store: store)
        case .status: return StatusRowView(item: item, chat: chat, store: store)
        case .followUps: return FollowUpsRowView(item: item, chat: chat, store: store)
        }
    }

    /// ‹ 2 / 3 › between a message's versions.
    func versions(_ data: ChatRowData) -> UIElement {
        HStack(spacing: 2) {
            Button(action: { [weak self] in self?.ask(data.previousVersion) }) { Image(icon: .chevronLeft) }
                .buttonStyle(.borderless)
                .disabled(data.previousVersion.isEmpty)
                .accessibilityLabel("Previous Version")
            Text(data.versions).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
            Button(action: { [weak self] in self?.ask(data.nextVersion) }) { Image(icon: .chevronRight) }
                .buttonStyle(.borderless)
                .disabled(data.nextVersion.isEmpty)
                .accessibilityLabel("Next Version")
        }
        .help("Versions of this message")
    }
}

/// What a message replies to: a bar and two lines.
func chatQuoteBlock(title: String, text: String, onTap: (() -> Void)?, onRemove: (() -> Void)?) -> UIElement {
    let column = HStack(alignment: .top, spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(ChatUI.medium(ChatUI.footnote)).foregroundColor(.secondaryLabel).lineLimit(1)
            Text(text).font(ChatUI.footnote).foregroundColor(.label).lineLimit(2)
        }
        .padding(Inset(left: 10))
        .overlay(alignment: .leading) { Rectangle(.accent).frame(width: 2) }
        Spacer(minLength: 0)
        if let onRemove {
            Button(action: onRemove) { Image(icon: .xmark) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Don't Reply to It")
                .help("Don't reply to it")
        }
    }
    .padding(Inset(vertical: 6, horizontal: 8))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
    guard let onTap else { return column }
    return column.onTapGesture(perform: onTap).help("Show the original")
}

/// One of your messages: its attachments, what it replies to, the text on its bubble (or the field it is edited in),
/// and its versions; Reply, Edit and Rewind on hover; Copy, Reply, Edit, Rewind and Fork in its menu.
final class UserRowView: ChatRowView {
    private var editor: TextEditor?

    override func make(_ data: ChatRowData) -> UIElement {
        var parts: [UIElement] = []
        if !data.attachments.isEmpty { parts.append(ChatUI.attachments(data.attachments, chat: self.chat, store: self.store)) }
        if !data.quoteTitle.isEmpty {
            let quote = data.quoteAction
            parts.append(chatQuoteBlock(title: data.quoteTitle, text: data.quoteText, onTap: { [weak self] in self?.ask(quote) }, onRemove: nil))
        }
        if data.editing {
            let editor = TextEditor(document: TextDocument(data.text)).lineWrapping(.soft).highlightsCurrentLine(false)
            editor.label = "Edit Message"
            self.editor = editor
            let turn = data.turn
            parts.append(VStack(alignment: .trailing, spacing: 8) {
                editor.frame(minHeight: 60, maxHeight: 220)
                    .padding(8)
                    .background(.contentBackground, in: .rect(cornerRadius: Theme.current.radii.lg))
                    .border(.border, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { [weak self] in self?.ask("edit:cancel") }.buttonStyle(.bordered)
                    Button("Send") { [weak self] in
                        guard let self, let text = self.editor?.document.string else { return }
                        self.store.request(.resend(self.chat, turn, text))
                    }
                    .buttonStyle(.borderedProminent)
                }
            })
        } else if !data.text.isEmpty {
            let message = ChatMessage(role: .user, title: data.title) {
                Text(data.text).font(ChatUI.body).lineLimit(nil)
            } actions: {
                () -> [UIElement] in data.buttons.map { ChatUI.button($0, chat: self.chat, store: self.store) }
            }
            parts.append(message)
        }
        if !data.extraButtons.isEmpty { parts.append(ChatUI.buttons(data.extraButtons, chat: self.chat, store: self.store, spacing: 10)) }
        if !data.versions.isEmpty { parts.append(HStack { Spacer(); self.versions(data) }) }
        let column = VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in parts }
            .frame(maxWidth: .infinity, alignment: .leading)
        return ChatUI.contextMenu(column, data.menu, chat: self.chat, store: self.store)
    }

    override func configure(_ data: ChatRowData, _ context: UIContext) {
        if data.editing { self.editor?.focus() }
    }
}

/// A reply's text: who wrote it, its thinking (folded), what it waits for while nothing has come, and the Markdown;
/// Copy and Reply on hover. Streaming text updates the Markdown in place: only its changed blocks are made again.
final class ReplyRowView: ChatRowView {
    private var message: ChatMessage?
    private var markdown: MarkdownText?
    private var thinking: ThinkingBlock?

    override func make(_ data: ChatRowData) -> UIElement {
        let markdown = MarkdownText(data.text)
        self.markdown = markdown
        let chat = self.chat
        let store = self.store
        markdown.onLinkTap = { [weak store] url in store?.request(.invoke(chat, "link:" + url.absoluteString)) }
        if data.runsCode {
            // Reads the row's data as it is now: a streamed reply changes only its text and this count.
            markdown.codeActions = { [weak store, weak self] block in
                guard ["bash", "sh", "zsh", "shell", "console", ""].contains(block.language.lowercased()),
                      (self?.shown.closedCodeBlocks ?? 0) > block.index else { return [] }
                let code = block.code
                let button = Button("Run") { store?.request(.invoke(chat, "run:" + code)) }
                    .buttonStyle(.borderless)
                    .help("Run it in the chat's terminal")
                guard let store else { return [button] }
                return [ChatUI.anchored("code-run:" + code.trimmingCharacters(in: .whitespacesAndNewlines), chat: chat, store: store, button)]
            }
        }
        // A later part of a long reply: its Markdown alone, where the message's content sits.
        if data.title.isEmpty, data.thinking.isEmpty, data.waiting.isEmpty, !data.streaming {
            self.message = nil
            self.thinking = nil
            let part = markdown.padding(Inset(left: ChatMessageMetrics.padding, right: ChatMessageMetrics.padding))
                .frame(maxWidth: .infinity, alignment: .leading)
            return ChatUI.contextMenu(part, data.menu, chat: chat, store: store)
        }
        var content: [UIElement] = []
        if !data.thinking.isEmpty {
            let block = ThinkingBlock(text: data.thinking, isStreaming: data.thinkingLive,
                                      summary: data.thinkingLive ? nil : data.thinkingSummary)
            self.thinking = block
            content.append(block)
        } else {
            self.thinking = nil
        }
        if !data.waiting.isEmpty {
            content.append(HStack(spacing: 8) {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                Text(data.waiting).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
            })
        }
        content.append(markdown)
        let message = ChatMessage(role: .assistant, title: data.title, isStreaming: data.streaming) {
            () -> [UIElement] in content
        } actions: {
            () -> [UIElement] in data.buttons.map { ChatUI.button($0, chat: chat, store: store) }
        }
        self.message = message
        return ChatUI.contextMenu(message, data.menu, chat: chat, store: store)
    }

    override func update(from old: ChatRowData, to new: ChatRowData, _ context: UIContext) -> Bool {
        guard old.sameExceptText(new), old.thinking.isEmpty == new.thinking.isEmpty else { return false }
        if new.text != old.text { self.markdown?.setMarkdown(new.text, context) }
        // A fence that just closed parses as the same block, which is kept: its bar is asked for Run again.
        if new.closedCodeBlocks != old.closedCodeBlocks, let markdown = self.markdown {
            let actions = markdown.codeActions
            markdown.codeActions = actions
        }
        if new.thinking != old.thinking { self.thinking?.setText(new.thinking, context) }
        return true
    }
}

func toolStatus(_ status: String) -> ToolCallStatus {
    switch status {
    case "running": .running
    case "waiting": .waiting
    case "done": .succeeded
    case "denied": .denied
    case "cancelled": .cancelled
    default: .failed
    }
}

/// One tool call: the library's card (status, what it does, its result when opened), under it what a closed step
/// shows (a diff, a command's last lines, a subagent's steps, its pictures, its short result), and while it waits on
/// the user, the permission question.
final class StepRowView: ChatRowView {
    private var card: ToolCallCard?

    override func make(_ data: ChatRowData) -> UIElement {
        let card = ToolCallCard(name: data.name, summary: data.title, status: toolStatus(data.status))
        self.card = card
        let toggle = data.toggleAction
        card.onExpandedChange = { [weak self] _ in self?.ask(toggle) }
        var parts: [UIElement] = [ChatUI.anchored("tool-step:" + data.turn, chat: self.chat, store: self.store, card)]
        if data.asking { parts.append(self.permission(data)) }
        return VStack(alignment: .leading, spacing: 4) { () -> [UIElement] in parts }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    override func configure(_ data: ChatRowData, _ context: UIContext) {
        guard let card = self.card else { return }
        card.setDetail(arguments: data.arguments, result: data.result.isEmpty ? nil : data.result, context)
        card.setIsExpanded(data.expanded, context)
        card.setFooter(self.footer(data), context)
        card.setMedia(self.preview(data), context)
    }

    override func update(from old: ChatRowData, to new: ChatRowData, _ context: UIContext) -> Bool {
        guard let card = self.card, old.asking == new.asking, old.permissionQuestion == new.permissionQuestion,
              old.toggleAction == new.toggleAction, old.turn == new.turn else { return false }
        card.setStatus(toolStatus(new.status), context)
        card.setSummary(new.title, context)
        card.setDetail(arguments: new.arguments, result: new.result.isEmpty ? nil : new.result, context)
        card.setIsExpanded(new.expanded, context)
        if old.added != new.added || old.removed != new.removed || old.review != new.review || old.buttons != new.buttons {
            card.setFooter(self.footer(new), context)
        }
        if old.diff != new.diff || old.lines != new.lines || old.moreTitle != new.moreTitle || old.resultLine != new.resultLine
            || old.attachments != new.attachments || old.failed != new.failed {
            card.setMedia(self.preview(new), context)
        }
        return true
    }

    /// The chips under the header: lines added and removed, auto mode's verdict, the step's buttons.
    private func footer(_ data: ChatRowData) -> [UIElement] {
        var out: [UIElement] = []
        if data.added > 0 { out.append(Text("+\(data.added)").font(ChatUI.footnote).foregroundColor(.success)) }
        if data.removed > 0 { out.append(Text("−\(data.removed)").font(ChatUI.footnote).foregroundColor(.destructive)) }
        if !data.review.isEmpty {
            out.append(ChatUI.symbol(data.reviewAllowed ? "checkmark.shield" : "xmark.shield", size: 10,
                                     color: data.reviewAllowed ? .tertiaryLabel : .warning).help(data.review))
        }
        if !out.isEmpty, !data.buttons.isEmpty { out.append(Spacer()) }
        out += data.buttons.map { ChatUI.button($0, chat: self.chat, store: self.store) }
        return out
    }

    /// What a closed step shows under its line.
    private func preview(_ data: ChatRowData) -> UIElement? {
        var parts: [UIElement] = []
        if !data.diff.isEmpty {
            parts.append(DiffView(title: data.diffTitle, lines: data.diff, maxVisibleLines: data.expanded ? 400 : 14))
        }
        if !data.resultLine.isEmpty {
            parts.append(HStack(alignment: .top, spacing: 5) {
                ChatUI.symbol("arrow.turn.down.right", size: 9, color: .tertiaryLabel)
                Text(data.resultLine).font(ChatUI.footnote).foregroundColor(data.failed ? .destructive : .secondaryLabel).lineLimit(2)
            })
        }
        if !data.lines.isEmpty {
            let lines = VStack(alignment: .leading, spacing: 1) { () -> [UIElement] in
                data.lines.map { line in
                    Text(line).font(data.linesMono ? ChatUI.mono : ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                }
            }
            parts.append(ChatUI.anchored((data.linesMono ? "command-tail:" : "task-steps:") + data.turn, chat: self.chat, store: self.store, lines))
        }
        if !data.moreTitle.isEmpty {
            let toggle = data.toggleAction
            parts.append(Button(data.moreTitle) { [weak self] in self?.ask(toggle) }.buttonStyle(.borderless))
        }
        if !data.attachments.isEmpty {
            parts.append(ChatUI.attachments(data.attachments, chat: self.chat, store: self.store, height: ChatSurfaceMetrics.toolImageHeight, tool: true))
        }
        guard !parts.isEmpty else { return nil }
        return VStack(alignment: .leading, spacing: 4) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Allow, Always Allow… and Deny for the call waiting on the user.
    private func permission(_ data: ChatRowData) -> UIElement {
        var column: [UIElement] = [Text(data.permissionQuestion).font(Theme.current.typography.headline).lineLimit(nil)]
        column += data.permissionNotes.map(ChatUI.notice)
        var buttons: [UIElement] = [
            Button("Allow") { [weak self] in self?.ask("permission:allow") }.buttonStyle(.borderedProminent),
        ]
        if !data.permissionAlways.isEmpty {
            buttons.append(Button(data.permissionAlways) { [weak self] in self?.ask("permission:always") }.buttonStyle(.bordered))
        }
        buttons.append(Button("Deny", role: .destructive) { [weak self] in self?.ask("permission:deny") }.buttonStyle(.bordered))
        buttons.append(Spacer())
        column.append(HStack(spacing: 6) { () -> [UIElement] in buttons })
        let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
        return VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in column }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.card, in: shape)
            .border(.warning, width: 1, in: shape)
    }
}

/// An `ask_user` call: while it waits, a choice card per question and Skip; once answered, its line.
final class QuestionRowView: ChatRowView {
    private var answers: [Int: ChoiceAnswer] = [:]

    override func make(_ data: ChatRowData) -> UIElement {
        self.answers = [:]
        guard data.asking else {
            let card = ToolCallCard(name: "ask_user", summary: data.title, status: toolStatus(data.status))
            return card
        }
        var parts: [UIElement] = []
        for (i, q) in data.questions.enumerated() {
            if !q.header.isEmpty {
                parts.append(Text(q.header.uppercased()).font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(.accent))
            }
            parts.append(ChoiceCard(question: q.question, options: q.options, allowOther: true, multiSelect: q.multiSelect) {
                [weak self] answer in self?.answered(i, answer, of: data)
            })
        }
        parts.append(HStack(spacing: 8) {
            Spacer()
            Button("Skip") { [weak self] in
                guard let self else { return }
                self.store.request(.answer(self.chat, data.turn, []))
            }
            .buttonStyle(.bordered)
            .help("Go on without answering")
        })
        return VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func answered(_ index: Int, _ answer: ChoiceAnswer, of data: ChatRowData) {
        self.answers[index] = answer
        guard self.answers.count == data.questions.count else { return }
        self.store.request(.answer(self.chat, data.turn, data.questions.indices.map { self.answers[$0] }))
    }
}

/// An `exit_plan` call: the plan, Open in Plans, and while it waits, Approve (in a mode) or Keep Planning with a note.
final class PlanRowView: ChatRowView {
    private var note: TextField?

    override func make(_ data: ChatRowData) -> UIElement {
        var parts: [UIElement] = [HStack(spacing: 6) { () -> [UIElement] in
            var row: [UIElement] = [
                ChatUI.symbol("doc.text.magnifyingglass", size: 11, color: .accent),
                Text("Plan").font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(.accent),
                Spacer(),
            ]
            if !data.planOpen.isEmpty {
                let open = data.planOpen
                row.append(Button("Open in Plans") { [weak self] in self?.ask(open) }.buttonStyle(.borderless)
                    .help("Show the plan in the side panel (it's saved with the chat)"))
            }
            return row
        }]
        parts.append(MarkdownText(data.plan))
        parts += data.buttons.map { ChatUI.button($0, chat: self.chat, store: self.store) }
        parts.append(Divider())
        if data.asking {
            let note = TextField("", text: "", prompt: "Note for the agent (optional)")
            self.note = note
            parts.append(HStack(spacing: 8) {
                Button("Approve, Auto-accept Edits") { [weak self] in self?.ask("plan:acceptEdits") }.buttonStyle(.borderedProminent)
                Button("Approve, Ask Each Time") { [weak self] in self?.ask("plan:ask") }.buttonStyle(.bordered)
                Spacer()
            })
            parts.append(HStack(spacing: 8) {
                note.frame(maxWidth: .infinity)
                Button("Keep Planning") { [weak self] in
                    guard let self else { return }
                    self.store.request(.keepPlanning(self.chat, self.note?.text ?? ""))
                }
                .buttonStyle(.bordered)
            })
        } else {
            parts.append(HStack(spacing: 6) {
                if data.status == "running" { AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(10) }
                Text(data.planStatus).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
            })
        }
        let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
        return VStack(alignment: .leading, spacing: 10) { () -> [UIElement] in parts }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.card, in: shape)
            .border(data.asking ? .accent : .border, width: data.asking ? 1 : 0.5, in: shape)
    }
}

/// A `todo_write` call: the list it wrote.
final class TodoRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        PlanChecklist(title: data.title, items: data.todos)
    }

    override func configure(_ data: ChatRowData, _ context: UIContext) {}
}

/// A live widget (`show_widget`): a card with its title and buttons (Expand, Reload, Copy the HTML, Save), over its
/// web view, one host per widget the chat keeps, sized to its page; "Building the widget…" while its HTML streams in,
/// the error when it failed.
final class WidgetRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
        let content: UIElement
        if data.failed {
            content = ChatUI.notice(ChatNotice(data.text.isEmpty ? "The widget couldn't be shown." : data.text, tone: .destructive))
                .padding(10)
        } else if data.status == "running" {
            content = HStack(spacing: 8) {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(12)
                Text("Building the widget…").font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                Spacer(minLength: 0)
            }
            .padding(10)
        } else if let host = self.store.existing(self.chat)?.host("widget:" + data.turn) {
            content = NativeView(host, sizing: .content).frame(maxWidth: .infinity)
        } else {
            content = Text("Interactive widget").font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ChatUI.symbol("square.on.square.dashed", size: 12, color: .accent)
                Text(data.title).font(ChatUI.callout).foregroundColor(.label).lineLimit(1)
                Spacer(minLength: 4)
                ChatUI.buttons(data.buttons, chat: self.chat, store: self.store, spacing: 2)
            }
            .padding(Inset(vertical: 0, horizontal: 10))
            .frame(height: 32)
            Divider()
            content
        }
        .frame(maxWidth: 640, alignment: .leading)
        .background(.card, in: shape)
        .clipShape(shape)
        .border(.border, width: 0.5, in: shape)
    }
}

/// Back-to-back look calls as one line ("Read 3 files"); a click opens each step's line.
final class LooksRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        let toggle = data.toggleAction
        var parts: [UIElement] = [
            Button(action: { [weak self] in self?.ask(toggle) }) {
                if data.status == "running" {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(12)
                } else {
                    Image(icon: .checkmark).foregroundColor(.success)
                }
                Text(data.title).font(ChatUI.callout).foregroundColor(.label).lineLimit(1)
                if data.expanded { Image(icon: .chevronDown).foregroundColor(.tertiaryLabel) } else { Image(icon: .chevronRight).foregroundColor(.tertiaryLabel) }
                Spacer()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(data.title)
            .help(data.expanded ? "Hide these steps" : "Show each step"),
        ]
        if data.expanded {
            parts.append(VStack(alignment: .leading, spacing: 2) { () -> [UIElement] in
                data.lines.map { Text($0).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1) }
            }.padding(Inset(left: 22)))
        }
        return VStack(alignment: .leading, spacing: 2) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Under a reply: a notice, its error (Try Again, Compact), Adopt Plan, and under a run's last reply its versions, its
/// buttons and its stats.
final class FootRowView: ChatRowView {
    private var detailsOpen = false

    override func make(_ data: ChatRowData) -> UIElement {
        var parts: [UIElement] = []
        if !data.notice.isEmpty {
            parts.append(ChatUI.notice(ChatNotice(data.notice, symbol: "info.circle", tone: .secondary)))
        }
        if !data.error.isEmpty {
            if data.error == "Stopped" {
                parts.append(ChatUI.notice(ChatNotice("Stopped", symbol: "stop.circle", tone: .secondary)))
            } else {
                parts.append(self.errorCard(data))
            }
        }
        if data.adoptPlan {
            // Adopt Plan: the reply wrote a plan as text and never presented it for approval.
            parts.append(VStack(alignment: .leading, spacing: 8) {
                ChatUI.notice(ChatNotice("No plan was presented for approval. Go ahead with this reply as the plan?",
                                         symbol: "doc.text.magnifyingglass", tone: .secondary))
                ChatUI.buttons(self.adopt(), chat: self.chat, store: self.store)
            }
            .padding(Inset(vertical: 8, horizontal: 10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md)))
        }
        if !data.buttons.isEmpty || !data.versions.isEmpty || !data.stats.isEmpty {
            var row: [UIElement] = []
            if !data.versions.isEmpty { row.append(self.versions(data)) }
            row += data.buttons.map { ChatUI.button($0, chat: self.chat, store: self.store) }
            if !data.stats.isEmpty {
                let stats = Text(data.stats).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                row.append(ChatUI.anchored("run-stats", chat: self.chat, store: self.store, data.statsHelp.isEmpty ? stats : stats.help(data.statsHelp)))
            }
            row.append(Spacer())
            let bar = HStack(spacing: 6) { () -> [UIElement] in row }
            parts.append(ChatUI.anchored(data.latest ? "run-buttons" : "run-buttons-old", chat: self.chat, store: self.store, bar))
        }
        return VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func adopt() -> [ChatButtonSpec] {
        [ChatButtonSpec("Approve, Auto-accept Edits", action: "adopt:acceptEdits",
                        help: "Use this reply as the plan: it's saved in Plans, and the agent carries it out, editing without asking",
                        style: .prominent, anchor: "adopt-plan"),
         ChatButtonSpec("Ask Each Time", action: "adopt:ask", help: "Use this reply as the plan; the agent asks before each edit and command")]
    }

    private func errorCard(_ data: ChatRowData) -> UIElement {
        var column: [UIElement] = [
            HStack(alignment: .top, spacing: 6) {
                ChatUI.symbol("exclamationmark.triangle", size: 11, color: .destructive)
                Text(data.error).font(ChatUI.semibold(ChatUI.callout)).foregroundColor(.destructive).lineLimit(nil)
            },
        ]
        if !data.errorDetail.isEmpty {
            let details = Text(data.errorDetail).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
            let slot = ChatSlot()
            column.append(ChatUI.anchored("error-details", chat: self.chat, store: self.store,
                Button("Details") { [weak self, weak slot] in
                    guard let self, let slot else { return }
                    self.detailsOpen.toggle()
                    slot.set(self.detailsOpen ? [details] : [], self.context)
                }.buttonStyle(.borderless)))
            column.append(slot)
        }
        if !data.errorButtons.isEmpty { column.append(ChatUI.buttons(data.errorButtons, chat: self.chat, store: self.store)) }
        return ChatUI.anchored("reply-error", chat: self.chat, store: self.store,
            VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in column }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.destructive.withAlpha(0.08), in: .rect(cornerRadius: Theme.current.radii.lg)))
    }
}

/// A child session's report or a flow's result: a card with its title, text and buttons.
final class EventRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ChatUI.symbol(data.detail.isEmpty ? "arrow.triangle.branch" : data.detail, size: 11, color: data.failed ? .destructive : .accent)
                Text(data.title).font(ChatUI.semibold(ChatUI.callout)).lineLimit(1)
                Spacer()
            }
            MarkdownText(data.text)
            ChatUI.buttons(data.buttons, chat: self.chat, store: self.store)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: shape)
        .border(.border, width: 0.5, in: shape)
    }
}

/// Where the conversation was summarized: a divider that opens to the summary.
final class SummaryRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        let toggle = data.toggleAction
        var parts: [UIElement] = [
            Button(action: { [weak self] in self?.ask(toggle) }) {
                Rectangle(.separator).frame(height: 1).frame(maxWidth: .infinity)
                if data.expanded { Image(icon: .chevronDown).foregroundColor(.secondaryLabel) } else { Image(icon: .chevronRight).foregroundColor(.secondaryLabel) }
                Text("Earlier conversation summarized").font(ChatUI.footnote).foregroundColor(.secondaryLabel).fixedSize()
                Rectangle(.separator).frame(height: 1).frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Earlier conversation summarized")
            .help("Older messages were replaced by a summary to save context (click to read it)"),
        ]
        if data.expanded {
            parts.append(MarkdownText(data.text).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md)))
        }
        return VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// While the agent works: what it's doing, for how long, and its to-do list.
final class StatusRowView: ChatRowView {
    private var activity: Text?
    private var clock: Text?

    override func make(_ data: ChatRowData) -> UIElement {
        let activity = Text(data.title).font(ChatUI.callout).foregroundColor(.label).lineLimit(1)
        let clock = Text(data.detail).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
        self.activity = activity
        self.clock = clock
        var parts: [UIElement] = [HStack(spacing: 8) {
            if data.asking {
                ChatUI.symbol("hand.raised.fill", size: 12, color: .warning).frame(width: 14)
            } else {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(12).frame(width: 14)
            }
            ChatUI.anchored("status-activity", chat: self.chat, store: self.store, activity)
            clock
            Spacer()
        }]
        if !data.notice.isEmpty { parts.append(ChatUI.notice(ChatNotice(data.notice, symbol: "arrow.triangle.swap", tone: .secondary)).padding(Inset(left: 22))) }
        if !data.todos.isEmpty {
            parts.append(ChatUI.anchored("status-todos", chat: self.chat, store: self.store,
                                         PlanChecklist(title: data.text, items: data.todos).padding(Inset(left: 22))))
        }
        return VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
    }

    override func update(from old: ChatRowData, to new: ChatRowData, _ context: UIContext) -> Bool {
        var a = old
        a.title = new.title
        a.detail = new.detail
        guard a == new else { return false }
        self.activity?.setText(new.title, context)
        self.clock?.setText(new.detail, context)
        return true
    }
}

/// The model's suggested next messages under its last reply; a click sends one.
final class FollowUpsRowView: ChatRowView {
    override func make(_ data: ChatRowData) -> UIElement {
        WrapStack(spacing: 6, lineSpacing: 6) { () -> [UIElement] in
            data.followUps.enumerated().map { i, text in
                Button(action: { [weak self] in self?.ask("followUp:\(i)") }) {
                    ChatUI.symbol("arrow.turn.down.right", size: 9)
                    Text(text).font(ChatUI.footnote).lineLimit(1)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(text)
                .help("Send “\(text)”")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
