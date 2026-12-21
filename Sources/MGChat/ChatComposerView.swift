import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// The composer and what sits above it: the to-do list, a card (rewind, a macOS permission), a bar of media waiting
/// for the user's OK, the notices, the MCP trust bar, what the message replies to, the queued message and the "/"
/// and "@" suggestions; then the library's `ChatComposer` around a `TextEditor` (↩ sends, ⇧↩ a new line), with the
/// attach and dictation buttons, the permission mode, the thinking effort, the context ring and the cold-model hint.
final class ChatComposerView: ChatModelView {
    let document: TextDocument
    let editor: TextEditor
    private let composer: ChatComposer
    private let above = ChatSlot()
    private let placeholder: ChatSlot
    private let placeholderText: Text
    private let popup: MentionPopup
    private var shown: ChatComposerData?
    private var revision = -1
    private var focusRevision = 0
    /// The draft the suggestions were closed for (Esc).
    private var dismissedFor: String?
    private var ring: PopoverHandle?
    private var ringAnchor: HittableView?
    /// Suppresses the echo of a text main gave us.
    private var settingText = false

    init(chat: ChatSurfaceChat, store: ChatSurfaceStore, inset: Float) {
        let document = TextDocument("")
        self.document = document
        let placeholder = ChatSlot()
        self.placeholder = placeholder
        let editor = TextEditor(document: document).lineWrapping(.soft).highlightsCurrentLine(false)
        editor.label = "Message"
        self.editor = editor
        let placeholderText = Text("").font(ChatUI.body).foregroundColor(.placeholder).lineLimit(1)
        self.placeholderText = placeholderText
        let box = ZStack(alignment: .topLeading) {
            editor.font(ChatUI.body)
            placeholder.allowsHitTesting(false)
        }
        self.composer = ChatComposer(editor: box)
        self.popup = MentionPopup()
        super.init(chat: chat, store: store)
        let id = chat.id
        self.composer.onSend = { [weak self] in self?.send() }
        self.composer.onStop = { [weak store] in store?.request(.stop(id)) }
        self.popup.onChoose = { [weak self] item in self?.choose(item.id) }
        editor.onTextChange = { [weak self] text in self?.typed(text) }
        editor.onCommand = { [weak self] command in self?.handle(command) ?? false }
        editor.onContentHeightChange = { [weak self] height in
            guard let self, let context = self.context else { return }
            self.composer.setEditorHeight(height, context)
        }
        editor.onPasteItems = { [weak store] items in
            let urls = items.compactMap { item -> URL? in if case .file(let url) = item { return url }; return nil }
            guard !urls.isEmpty else { return false }
            store?.request(.drop(id, urls))
            return true
        }
        let column = VStack(alignment: .leading, spacing: 6) {
            self.above
            self.composer
        }
        self.slot.set([column
            .padding(Inset(vertical: 12, horizontal: inset))
            .frame(maxWidth: ChatSurfaceMetrics.columnWidth)
            .frame(maxWidth: .infinity)], nil)
    }

    func focus() { self.editor.focus() }

    override func refresh(_ context: UIContext) {
        let data = self.model.composer
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        if data.draftRevision != self.revision {
            self.revision = data.draftRevision
            if self.document.string != data.draft {
                self.settingText = true
                self.document.setText(data.draft)
                self.settingText = false
            }
        }
        if data.focusRevision != self.focusRevision {
            self.focusRevision = data.focusRevision
            self.editor.focus()
        }
        self.updatePlaceholder(data, context)
        self.composer.setRunning(data.running, context)
        self.composer.setCanSend(self.canSend(data), context)
        if old?.attachments != data.attachments || old?.preparing != data.preparing {
            var chips: [UIElement] = []
            if !data.attachments.isEmpty { chips.append(ChatUI.attachments(data.attachments, chat: self.id, store: self.store)) }
            if !data.preparing.isEmpty {
                chips.append(HStack(spacing: 6) {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(10)
                    Text(data.preparing).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                })
            }
            self.composer.setAttachments(chips, context)
        }
        if old == nil || !Self.sameBar(old!, data) { self.composer.setAccessories(self.accessories(data), context) }
        if old == nil || !Self.sameAbove(old!, data) { self.above.set(self.aboveParts(data), context) }
        self.updateSuggestions(data, context)
    }

    private func canSend(_ data: ChatComposerData) -> Bool {
        let typed = self.document.string.contains { !$0.isWhitespace }
        return data.canSend || typed
    }

    private func updatePlaceholder(_ data: ChatComposerData, _ context: UIContext) {
        self.placeholderText.setText(data.placeholder, context)
        self.placeholder.set(self.document.string.isEmpty ? [self.placeholderText] : [], context)
    }

    // MARK: Typing

    private func typed(_ text: String) {
        guard let context = self.context, let data = self.shown else { return }
        self.placeholder.set(text.isEmpty ? [self.placeholderText] : [], context)
        self.composer.setCanSend(self.canSend(data), context)
        if self.dismissedFor != nil, self.dismissedFor != text { self.dismissedFor = nil }
        guard !self.settingText else { return }
        self.store.request(.draft(self.id, text))
    }

    private func send() {
        let text = self.document.string
        // The text goes with the send: main may not have had the last keystroke yet.
        self.store.request(.draft(self.id, text))
        self.store.request(.send(self.id))
    }

    private var suggestionsShown: Bool {
        guard let data = self.shown else { return false }
        return !data.suggestions.isEmpty && self.dismissedFor != self.document.string
    }

    private func updateSuggestions(_ data: ChatComposerData, _ context: UIContext) {
        let items = data.suggestions.enumerated().map { i, s in
            MentionItem(id: "\(i)", group: s.file.isEmpty ? "Skills" : "Files", letter: s.file.isEmpty ? "/" : "@",
                        hue: s.file.isEmpty ? .purple : .blue, label: s.label, detail: s.detail.isEmpty ? nil : s.detail)
        }
        self.popup.setItems(items, context)
    }

    private func choose(_ id: String) {
        guard let data = self.shown, let i = Int(id), i < data.suggestions.count else { return }
        let draft = data.suggestions[i].draft
        self.settingText = true
        self.document.setText(draft)
        self.settingText = false
        self.store.request(.draft(self.id, draft))
        self.editor.focus()
    }

    /// ↩ sends (or takes the highlighted suggestion), ⇧↩ and ⌥↩ a new line, ↑/↓ and ⇥ for the suggestions, ↑ in an
    /// empty field brings back the last message, Esc closes the suggestions or stops the reply, ⇧⇥ switches the mode.
    private func handle(_ command: EditorCommand) -> Bool {
        guard let data = self.shown, let context = self.context else { return false }
        let flags = NSEvent.modifierFlags
        if self.suggestionsShown {
            switch command {
            case .move(.visualLine, let forward, false):
                self.popup.moveSelection(by: forward ? 1 : -1, context)
                return true
            case .insertTab:
                self.popup.chooseSelected()
                return true
            case .insertNewline where !flags.contains(.shift) && !flags.contains(.option):
                // A complete "/compact" is sent, not completed again.
                if let item = self.popup.selectedItem, let i = Int(item.id), i < data.suggestions.count,
                   data.suggestions[i].draft.trimmingCharacters(in: .whitespaces) != self.document.string {
                    self.popup.chooseSelected()
                } else {
                    self.send()
                }
                return true
            case .cancel:
                self.dismissedFor = self.document.string
                self.above.set(self.aboveParts(data), context)
                return true
            default:
                break
            }
        }
        switch command {
        case .insertNewline:
            if flags.contains(.shift) || flags.contains(.option) { return false }
            self.send()
            return true
        case .insertBacktab:
            guard data.cyclesMode else { return false }
            self.ask("mode:cycle")
            return true
        case .move(.visualLine, false, false) where self.document.string.isEmpty:
            self.ask("recall")
            return true
        case .cancel:
            guard data.running, !data.cardWaits else { return false }
            self.store.request(.stop(self.id))
            return true
        default:
            return false
        }
    }

    // MARK: The bar under the field

    private static func sameBar(_ a: ChatComposerData, _ b: ChatComposerData) -> Bool {
        a.modeTitle == b.modeTitle && a.modeSymbol == b.modeSymbol && a.modeTone == b.modeTone && a.modeMenu == b.modeMenu
            && a.modeHelp == b.modeHelp && a.effortTitle == b.effortTitle && a.effortMenu == b.effortMenu
            && a.contextShare == b.contextShare && a.contextText == b.contextText && a.contextHelp == b.contextHelp
            && a.showsCompact == b.showsCompact && a.compacting == b.compacting && a.canCompact == b.canCompact
            && a.coldHint == b.coldHint && a.canDictate == b.canDictate && a.dictating == b.dictating
            && a.contextParts == b.contextParts && a.contextDetail == b.contextDetail
    }

    private func accessories(_ data: ChatComposerData) -> [UIElement] {
        let id = self.id
        let store = self.store
        var out: [UIElement] = [
            Button(action: { [weak store] in store?.request(.invoke(id, "attach")) }) { ChatUI.symbol("paperclip", size: 12) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Attach Files")
                .help("Attach images, videos or text files (or drop them on the chat)"),
        ]
        if data.canDictate {
            out.append(Button(action: { [weak store] in store?.request(.invoke(id, "dictate")) }) {
                ChatUI.symbol(data.dictating ? "mic.fill" : "mic", size: 12, color: data.dictating ? .destructive : .secondaryLabel)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(data.dictating ? "Stop Dictation" : "Dictate")
            .help(data.dictating ? "Stop listening" : "Dictate: type what you say"))
        }
        if !data.modeTitle.isEmpty {
            let tone: float4 = data.modeTone == "warning" ? .warning : data.modeTone == "accent" ? .accent : .secondaryLabel
            let mode = HStack(spacing: 4) {
                ChatUI.symbol(data.modeSymbol, size: 10, color: tone)
                ChatUI.menu(data.modeTitle, data.modeMenu, chat: id, store: store)
            }
            out.append(ChatUI.anchored("permission-mode", chat: id, store: store, mode.help(data.modeHelp)))
        }
        if !data.effortTitle.isEmpty {
            out.append(HStack(spacing: 4) {
                ChatUI.symbol("brain", size: 10)
                ChatUI.menu(data.effortTitle, data.effortMenu, chat: id, store: store)
            }
            .help(data.effortHelp))
        }
        if data.contextShare >= 0 {
            let tint: float4 = data.contextShare >= 0.9 ? .destructive : data.contextShare >= 0.6 ? .warning : .accent
            let r: Float = (ChatSurfaceMetrics.ringSide - 2.5) / 2
            let c = ChatSurfaceMetrics.ringSide / 2
            let ring = VectorCanvas(width: ChatSurfaceMetrics.ringSide, height: ChatSurfaceMetrics.ringSide) {
                Circle(center: float2(c, c), radius: r).stroke(.label.withAlpha(0.16), lineWidth: 2.5)
                Circle(center: float2(c, c), radius: r).stroke(tint, lineWidth: 2.5).trim(from: 0, to: min(max(data.contextShare, 0), 1))
                    .rotationEffect(-90)
            }
            let label = HStack(spacing: 5) {
                ring
                Text(data.contextText).font(ChatUI.footnote).foregroundColor(data.contextShare >= 0.6 ? tint : .secondaryLabel)
            }
            let hit = label.onTap { [weak self] _ in self?.openContext() }
            hit.pointerStyle = .link
            self.ringAnchor = hit
            out.append(ChatUI.anchored("context-meter", chat: id, store: store,
                                       hit.help(data.contextHelp)))
            if data.showsCompact || data.compacting {
                out.append(Button(data.compacting ? "Compacting…" : "Compact") { [weak store] in store?.request(.invoke(id, "compact")) }
                    .buttonStyle(.bordered)
                    .disabled(!data.canCompact)
                    .help("Replace the conversation so far with a summary, freeing up context"))
            }
        }
        if !data.coldHint.isEmpty {
            let hint = HStack(spacing: 4) {
                ChatUI.symbol("moon.zzz", size: 10)
                Text(data.coldHint).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
            }
            out.append(ChatUI.anchored("cold-hint", chat: id, store: store, hint.help(data.coldHelp)))
        }
        return out
    }

    /// The ring's popover: tokens of the limit, the parts that fill it, and Compact.
    private func openContext() {
        guard let context = self.context, let data = self.shown, let anchor = self.ringAnchor, self.ring?.isPresented != true else { return }
        let id = self.id
        let store = self.store
        var rows: [UIElement] = [
            HStack {
                Text("Context").font(Theme.current.typography.headline)
                Spacer()
                Text(data.contextDetail).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
            },
            HStack(spacing: 1) { () -> [UIElement] in
                data.contextParts.map { p in
                    Rectangle(.hue(p.hue)).frame(width: max(1, 272 * p.share), height: 8)
                } + [Rectangle(.label.withAlpha(0.1)).frame(maxWidth: .infinity).frame(height: 8)]
            }
            .clipShape(.capsule),
            Text("Compacts by itself at \(Int(data.contextCompactAt * 100))%").font(ChatUI.footnote).foregroundColor(.tertiaryLabel),
        ]
        for p in data.contextParts {
            rows.append(HStack(spacing: 8) {
                Rectangle(.clear).frame(width: 7, height: 7).background(.hue(p.hue), in: .circle)
                Text(p.name).font(Theme.current.typography.subheadline)
                Spacer()
                Text(p.tokens).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
            })
        }
        rows.append(Divider())
        rows.append(HStack(spacing: 10) {
            Text(data.contextNote).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
            Spacer()
            Button(data.compacting ? "Compacting…" : "Compact") { [weak store] in store?.request(.invoke(id, "compact")) }
                .buttonStyle(.bordered)
                .disabled(!data.canCompact)
        })
        let card = VStack(alignment: .leading, spacing: 10) { () -> [UIElement] in rows }.padding(14).frame(width: 300)
        self.ring = context.presentPopover(card, anchor: anchor, alignment: .leading) { [weak self] in self?.ring = nil }
    }

    // MARK: Above the field

    private static func sameAbove(_ a: ChatComposerData, _ b: ChatComposerData) -> Bool {
        a.todos == b.todos && a.todosTitle == b.todosTitle && a.todosCollapsed == b.todosCollapsed && a.card == b.card && a.bar == b.bar
            && a.notices == b.notices && a.trust == b.trust && a.quoteTitle == b.quoteTitle && a.quoteText == b.quoteText
            && a.queued == b.queued && a.queuedTitle == b.queuedTitle && a.suggestions == b.suggestions
    }

    private func aboveParts(_ data: ChatComposerData) -> [UIElement] {
        let id = self.id
        let store = self.store
        var parts: [UIElement] = []
        if !data.todos.isEmpty {
            let toggle = Button(action: { [weak store] in store?.request(.invoke(id, "todos:toggle")) }) {
                if data.todosCollapsed { Image(icon: .chevronRight) } else { Image(icon: .chevronDown) }
                Text(data.todosTitle).font(ChatUI.medium(ChatUI.footnote))
                Spacer()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tasks")
            if data.todosCollapsed {
                parts.append(toggle)
            } else {
                parts.append(VStack(alignment: .leading, spacing: 4) {
                    toggle
                    PlanChecklist(title: "", items: data.todos)
                })
            }
        }
        if let card = data.card {
            var column: [UIElement] = [Text(card.title).font(ChatUI.medium(ChatUI.callout)).lineLimit(nil)]
            column += card.lines.map { Text($0).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil) }
            column += card.mono.map { Text($0).font(ChatUI.mono).lineLimit(1).truncationMode(.middle) }
            if !card.note.isEmpty { column.append(Text(card.note).font(ChatUI.footnote).foregroundColor(.secondaryLabel)) }
            column.append(ChatUI.buttons(card.buttons, chat: id, store: store))
            let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
            var element: UIElement = VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in column }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.card, in: shape)
                .border(.accent, width: 1, in: shape)
            if !card.anchor.isEmpty { element = ChatUI.anchored(card.anchor, chat: id, store: store, element) }
            parts.append(element)
        }
        if !data.bar.isEmpty {
            parts.append(ChatUI.anchored("character-media-bar", chat: id, store: store, VStack(spacing: 0) { () -> [UIElement] in
                data.bar.map { row in
                    HStack(spacing: 8) {
                        Text(row.text).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        Spacer()
                        ChatUI.buttons(row.buttons, chat: id, store: store)
                    }
                    .padding(Inset(vertical: 6, horizontal: 10))
                }
            }
            .background(.accent.withAlpha(0.06), in: .rect(cornerRadius: Theme.current.radii.md))))
        }
        parts += data.notices.map(ChatUI.notice)
        if !data.trust.isEmpty {
            parts.append(ChatUI.anchored("mcp-trust-bar", chat: id, store: store, HStack(spacing: 8) {
                ChatUI.notice(ChatNotice(data.trust))
                Button("Trust") { [weak store] in store?.request(.invoke(id, "mcp:trust")) }
                    .buttonStyle(.bordered)
                    .help("Let this project's MCP servers run: they can run programs on this Mac")
                Button("Not Now") { [weak store] in store?.request(.invoke(id, "mcp:dismiss")) }.buttonStyle(.bordered)
            }
            .padding(Inset(vertical: 6, horizontal: 8))
            .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))))
        }
        if !data.quoteTitle.isEmpty {
            parts.append(chatQuoteBlock(title: data.quoteTitle, text: data.quoteText,
                                        onTap: { [weak store] in store?.request(.invoke(id, "quote:show")) },
                                        onRemove: { [weak store] in store?.request(.invoke(id, "quote:remove")) }))
        }
        if !data.queued.isEmpty {
            parts.append(ChatUI.anchored("queued-bar", chat: id, store: store, HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(data.queuedTitle).font(ChatUI.medium(ChatUI.footnote)).foregroundColor(.secondaryLabel)
                    Text(data.queued).font(ChatUI.footnote).lineLimit(3)
                }
                .padding(Inset(left: 10))
                .overlay(alignment: .leading) { Rectangle(.secondaryLabel).frame(width: 2) }
                Spacer()
                Button("Edit") { [weak store] in store?.request(.invoke(id, "queued:edit")) }
                    .buttonStyle(.bordered)
                    .help("Back into the field, to change it")
                Button(action: { [weak store] in store?.request(.invoke(id, "queued:remove")) }) { Image(icon: .xmark) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Don't Send It")
                    .help("Don't send it")
            }
            .padding(Inset(vertical: 6, horizontal: 8))
            .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))))
        }
        if !data.suggestions.isEmpty, self.dismissedFor != self.document.string {
            parts.append(ChatUI.anchored("composer-suggestions", chat: id, store: store, VStack(alignment: .leading, spacing: 2) {
                self.popup
                Text("↑↓ to move · ↩ or ⇥ to choose · esc to close").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }))
        }
        return parts
    }
}
