import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// A part of a chat surface that follows the chat's model: made again when what it shows changes. Hand-built.
class ChatModelView: SingleChildElement {
    let chat: ChatSurfaceChat
    let store: ChatSurfaceStore
    weak var context: UIContext?
    let slot = ChatSlot()

    init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        self.chat = chat
        self.store = store
        super.init()
        self.child = self.slot
    }

    var model: ChatSurfaceModel { self.chat.model }
    var id: String { self.chat.id }

    override func mount(_ context: UIContext) {
        self.context = context
        self.model.__observers(named: "*").add(self, token: 0)
    }

    override func onMount(_ context: UIContext) { self.refresh(context) }

    override func unmount(_ context: UIContext) {
        self.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    func refresh(_ context: UIContext) {}

    func ask(_ action: String) {
        guard !action.isEmpty else { return }
        self.store.request(.invoke(self.id, action))
    }
}

/// The header: the model and its GPU in one menu, the engine's state, the feature's items, and the chat's cost.
/// Wraps onto a second line when the column is narrow (the Graph Helper's).
final class ChatHeaderView: ChatModelView {
    private var shown: ChatHeaderData?

    override func refresh(_ context: UIContext) {
        let data = self.model.header
        guard data != self.shown else { return }
        self.shown = data
        self.slot.set([self.make(data)], self.shown == nil ? nil : context)
    }

    private func make(_ data: ChatHeaderData) -> UIElement {
        var items: [UIElement] = [ChatUI.menu(data.modelTitle, data.modelMenu, chat: self.id, store: self.store, help: data.modelHelp)]
        if !data.engine.isEmpty {
            items.append(HStack(spacing: 6) {
                Rectangle(.clear).frame(width: 7, height: 7).background(Self.dot(data.engineState), in: .circle)
                Text(data.engine).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
            }
            .frame(height: 24)
            .help(data.modelHelp))
        }
        for item in data.items {
            var element: UIElement
            if !item.menu.isEmpty {
                element = ChatUI.menu(item.title, item.menu, chat: self.id, store: self.store, help: item.help)
            } else if !item.action.isEmpty {
                element = ChatUI.button(ChatButtonSpec(item.title, action: item.action, symbol: item.symbol, help: item.help), chat: self.id, store: self.store)
            } else {
                element = Text(item.title).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1).frame(height: 24)
                if !item.help.isEmpty { element = element.help(item.help) }
            }
            if !item.anchor.isEmpty { element = ChatUI.anchored(item.anchor, chat: self.id, store: self.store, element) }
            items.append(element)
        }
        if !data.cost.isEmpty {
            items.append(Text(data.cost).font(ChatUI.footnote).foregroundColor(.secondaryLabel).frame(height: 24).help(data.costHelp))
        }
        return WrapStack(spacing: 10, lineSpacing: 6) { () -> [UIElement] in items }
            .padding(Inset(vertical: 10, horizontal: 14))
            .frame(maxWidth: .infinity, minHeight: ChatSurfaceMetrics.headerHeight, alignment: .leading)
    }

    static func dot(_ state: String) -> float4 {
        switch state {
        case "ready": .success
        case "starting", "loading": .warning
        case "failed": .destructive
        default: .tertiaryLabel
        }
    }
}

/// Bypass Permissions' warning and a graph helper's Undo.
final class ChatBannersView: ChatModelView {
    private var shown: ChatBannerData?

    override func refresh(_ context: UIContext) {
        let data = self.model.banners
        guard data != self.shown else { return }
        self.shown = data
        var parts: [UIElement] = []
        if !data.bypass.isEmpty {
            parts.append(ChatUI.notice(ChatNotice(data.bypass, symbol: "exclamationmark.triangle.fill"))
                .padding(Inset(vertical: 6, horizontal: 14))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.warning.withAlpha(0.12)))
        }
        if !data.undo.isEmpty {
            let undo = data.undoAction
            parts.append(HStack(spacing: 8) {
                ChatUI.symbol("wand.and.sparkles", size: 11, color: .accent)
                Text(data.undo).font(ChatUI.footnote).lineLimit(1).help(data.undoHelp)
                Spacer()
                Button("Undo") { [weak self] in self?.ask(undo) }
                    .buttonStyle(.bordered)
                    .help("Put the workflow back as it was before this reply (also Edit › Undo Graph Helper)")
            }
            .padding(Inset(vertical: 6, horizontal: 12))
            .background(.accent.withAlpha(0.08)))
        }
        self.slot.set(parts, context)
    }
}

/// What shows instead of the transcript before the first message.
final class ChatEmptyView: ChatModelView {
    private var shown: ChatEmptyData?

    override func refresh(_ context: UIContext) {
        let data = self.model.empty
        guard data != self.shown else { return }
        self.shown = data
        guard data.shown else {
            self.slot.set([], context)
            return
        }
        var parts: [UIElement] = [
            Spacer(),
            ChatUI.symbol(data.symbol, size: 28, color: .tertiaryLabel),
            Text(data.title).font(Theme.current.typography.title).lineLimit(2),
            Text(data.message).font(ChatUI.callout).foregroundColor(.secondaryLabel).lineLimit(nil).frame(maxWidth: 440),
        ]
        if let button = data.button { parts.append(ChatUI.button(button, chat: self.id, store: self.store)) }
        if !data.suggestions.isEmpty {
            parts.append(VStack(spacing: 6) { () -> [UIElement] in
                data.suggestions.enumerated().map { i, s in
                    Button(s) { [weak self] in self?.ask("suggest:\(i)") }.buttonStyle(.bordered)
                }
            })
        }
        parts.append(Spacer())
        self.slot.set([VStack(alignment: .center, spacing: 14) { () -> [UIElement] in parts }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)], context)
    }
}

/// The transcript: the chat's rows in the library's `ChatTranscript` (lazy rows, pinned to the bottom while there,
/// Jump to latest), listed by hand from the chat's store, and its scroll requests (a quote's original, find).
final class ChatTranscriptView: SingleChildElement {
    let chat: ChatSurfaceChat
    let store: ChatSurfaceStore
    let transcript: ChatTranscript<ModelsRowID>
    weak var context: UIContext?
    private var revision = 0
    private var rows: [ModelsRowID] = []

    init(chat: ChatSurfaceChat, store: ChatSurfaceStore, inset: Float) {
        self.chat = chat
        self.store = store
        let id = chat.id
        let width = ChatSurfaceMetrics.columnWidth - 2 * inset
        self.rows = chat.rows
        self.transcript = ChatTranscript("Transcript " + id, items: self.rows, spacing: 0) { [weak store, weak chat] row in
            guard let store, let chat, let item = chat.item(row.id) else { return EmptyElement() }
            return ChatRowView.make(item, chat: id, store: store)
                .frame(maxWidth: width, alignment: .leading)
                .padding(Inset(vertical: 0, horizontal: inset))
                .frame(maxWidth: .infinity)
        }
        super.init()
        self.child = self.transcript
        self.transcript.onPinnedChange = { [weak chat] pinned in chat?.model.pinned = pinned }
    }

    override func mount(_ context: UIContext) {
        self.context = context
        self.chat.changes.add(self, token: 0)
        self.chat.model.__observers(named: "request").add(self, token: 1)
        ChatPerfProbe.shared.register(self, chat: self.chat.id)
    }

    override func onMount(_ context: UIContext) {
        self.refreshRows(context)
        self.revision = self.chat.model.request.revision
    }

    override func unmount(_ context: UIContext) {
        self.chat.changes.remove(self)
        self.chat.model.__observers(named: "request").remove(self)
        ChatPerfProbe.shared.unregister(chat: self.chat.id, self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        if token == 0 { self.refreshRows(context) } else { self.followRequest(context) }
    }

    private func refreshRows(_ context: UIContext) {
        let rows = self.chat.rows
        guard rows != self.rows else { return }
        // A reply streaming in adds rows at the end: append them one by one, not a whole new list.
        if rows.count > self.rows.count, Array(rows.prefix(self.rows.count)) == self.rows {
            for (i, row) in rows.enumerated().dropFirst(self.rows.count) { self.transcript.insertRow(row, at: i, context) }
        } else {
            self.transcript.setItems(rows, context)
        }
        self.rows = rows
    }

    private func followRequest(_ context: UIContext) {
        let request = self.chat.model.request
        guard request.revision != self.revision else { return }
        self.revision = request.revision
        guard !request.row.isEmpty else { return }
        if request.row == "bottom" {
            self.transcript.scrollToBottom(context, animation: Theme.current.motion.interaction)
            return
        }
        let anchor: ChatTranscriptAnchor = request.anchor == "top" ? .top : request.anchor == "bottom" ? .bottom : .center
        self.transcript.scrollTo(id: request.row, anchor: anchor, context)
    }
}

/// One chat as MetalGraphics draws it (docs/metalgraphics-migration-plan.md, phase 5.4): the header, the banners,
/// the app's bar, the transcript (or the empty state, or a coding chat's expanded editor), the app's card, the
/// composer, and a coding chat's side panel (still SwiftUI, in a native view). The app's `ChatBridge` keeps the
/// chat's store in step with the chat on main.
public final class ChatSurface: SingleChildElement {
    public let chat: ChatSurfaceChat
    public let store: ChatSurfaceStore
    public let compact: Bool
    let transcriptView: ChatTranscriptView
    let composerView: ChatComposerView
    private let centre = ChatSlot()
    private let side = ChatSlot()
    private let bar = ChatSlot()
    private let gate = ChatSlot()
    private lazy var transcriptBox: UIElement = self.transcriptView.frame(maxWidth: .infinity, maxHeight: .infinity)
    private var editorBox: UIElement?
    private var sideBox: (host: ObjectIdentifier, width: Float, element: UIElement)?
    private weak var context: UIContext?
    private var layout: (side: Bool, expanded: Bool, empty: Bool, bar: String, gate: String, width: Float)?

    public init(chat: ChatSurfaceChat, store: ChatSurfaceStore = .shared, compact: Bool = false) {
        self.chat = chat
        self.store = store
        self.compact = compact
        let inset = compact ? ChatSurfaceMetrics.compactInset : ChatSurfaceMetrics.inset
        self.transcriptView = ChatTranscriptView(chat: chat, store: store, inset: inset)
        self.composerView = ChatComposerView(chat: chat, store: store, inset: inset)
        super.init()
        let id = chat.id
        let column = VStack(spacing: 0) {
            ChatHeaderView(chat: chat, store: store)
            Divider()
            ChatBannersView(chat: chat, store: store)
            self.bar
            ZStack(alignment: .top) {
                self.centre
                ChatEmptyView(chat: chat, store: store)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            self.gate
            self.composerView
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        self.child = HStack(spacing: 0) {
            column
            self.side
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.contentBackground)
        .dropDestination(for: ExternalItem.self, action: { [weak store] items, _ in
            let urls = items.compactMap { item -> URL? in if case .file(let url) = item { return url }; return nil }
            guard !urls.isEmpty else { return false }
            store?.request(.drop(id, urls))
            return true
        })
        self.applyLayout(nil)
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.chat.model.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.applyLayout(context) }

    public override func unmount(_ context: UIContext) {
        self.chat.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.applyLayout(context)
    }

    /// The transcript in it: what automation scrolls.
    public var transcript: AnyChatTranscript { self.transcriptView.transcript }

    /// Gives the composer the keyboard.
    public func focusComposer() { self.composerView.focus() }

    private func applyLayout(_ context: UIContext?) {
        let m = self.chat.model
        let now = (side: m.sideShown && !self.compact, expanded: m.editorExpanded, empty: m.empty.shown,
                   bar: m.hasBar ? m.barPart : "", gate: m.hasGate ? m.gatePart : "", width: m.sideWidth)
        if let l = self.layout, l.side == now.side, l.expanded == now.expanded, l.empty == now.empty, l.bar == now.bar,
           l.gate == now.gate, l.width == now.width { return }
        let old = self.layout
        self.layout = now
        let id = self.chat.id
        if now.expanded, let editor = self.chat.host("editor") {
            let box = self.editorBox ?? NativeView(editor).frame(maxWidth: .infinity, maxHeight: .infinity)
            self.editorBox = box
            self.centre.set([box], context)
        } else if now.empty {
            self.centre.set([], context)
        } else {
            self.centre.set([self.transcriptBox], context)
        }
        if now.side != old?.side || now.width != old?.width {
            if now.side, let host = self.chat.host("side") {
                if self.sideBox?.host != ObjectIdentifier(host) || self.sideBox?.width != now.width {
                    let element: UIElement = HStack(spacing: 0) {
                        Divider()
                        NativeView(host).frame(width: now.width).frame(maxHeight: .infinity)
                    }
                    self.sideBox = (ObjectIdentifier(host), now.width, element)
                }
                self.side.set([self.sideBox!.element], context)
            } else {
                self.side.set([], context)
            }
        }
        if now.bar != old?.bar { self.bar.set(now.bar.isEmpty ? [] : [self.store.makePart(now.bar, chat: id)].compactMap { $0 }, context) }
        if now.gate != old?.gate { self.gate.set(now.gate.isEmpty ? [] : [self.store.makePart(now.gate, chat: id)].compactMap { $0 }, context) }
    }
}
