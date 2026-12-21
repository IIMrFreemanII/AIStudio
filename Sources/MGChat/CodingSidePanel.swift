import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import UniformTypeIdentifiers

/// A part of the side panel that follows some of the chat's `CodingSideModel`: `refresh` runs when one of `watched`
/// changes, and makes again what changed. Hand-built, as the chat surface is.
class SideView: SingleChildElement {
    let chat: ChatSurfaceChat
    let store: ChatSurfaceStore
    weak var context: UIContext?

    init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        self.chat = chat
        self.store = store
        super.init()
    }

    var side: CodingSideModel { self.chat.side }
    var id: String { self.chat.id }
    /// The model's properties this part shows.
    var watched: [String] { [] }

    override func mount(_ context: UIContext) {
        self.context = context
        for name in self.watched { self.side.__observers(named: name).add(self, token: 0) }
    }

    override func onMount(_ context: UIContext) { self.refresh(context) }

    override func unmount(_ context: UIContext) {
        for name in self.watched { self.side.__observers(named: name).remove(self) }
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

    func report(_ field: String, _ text: String) { self.store.request(.field(self.id, field, text)) }

    func anchored(_ name: String, _ element: UIElement) -> UIElement {
        ChatUI.anchored(name, chat: self.id, store: self.store, element)
    }

    func button(_ spec: ChatButtonSpec) -> UIElement { ChatUI.button(spec, chat: self.id, store: self.store) }

    /// An SF Symbol button, at least 18 points square (a flat symbol, ↔, is still easy to hit).
    func icon(_ symbol: String, _ label: String, help: String, action: String, enabled: Bool = true, anchor: String = "") -> UIElement {
        let button = Button(action: { [weak self] in self?.ask(action) }) {
            ChatUI.symbol(symbol, size: 11, color: .secondaryLabel).frame(minWidth: 18, minHeight: 18)
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .help(help)
        return anchor.isEmpty ? button : self.anchored(anchor, button)
    }

    func menuItems(_ entries: [ChatMenuEntry]) -> [UIElement] { ChatUI.menuItems(entries, chat: self.id, store: self.store) }
}

/// A text field that reports what is typed and takes main's text only when main changed it (`SideText.revision`).
final class SideField {
    let field: TextField
    private var revision = -1

    init(_ label: String, prompt: String, onChange: @escaping (String) -> Void) {
        // No label of its own on screen (the pane's header says what it is): automation finds it by its prompt.
        self.field = TextField("", text: "", prompt: prompt, onTextChange: onChange).accessibilityLabel(label)
    }

    func take(_ value: SideText, _ context: UIContext) {
        guard value.revision != self.revision else { return }
        self.revision = value.revision
        if self.field.text != value.text { self.field.setText(value.text, context) }
    }
}

/// A box of a few lines of text (a commit message, a description), on the library's `TextEditor`: it reports what is
/// typed and takes main's text when main changed it.
final class SideTextArea: SingleChildElement {
    let document = TextDocument("")
    let editor: TextEditor
    private var revision = -1
    private var setting = false
    private let placeholder = ChatSlot()
    private let placeholderText: Text

    init(label: String, prompt: String, height: Float, mono: Bool = false, onChange: @escaping (String) -> Void) {
        let editor = TextEditor(document: self.document).lineWrapping(.soft).highlightsCurrentLine(false)
        editor.label = label
        self.editor = editor
        self.placeholderText = Text(prompt).font(ChatUI.callout).foregroundColor(.placeholder).lineLimit(1)
        super.init()
        editor.onTextChange = { [weak self] text in
            guard let self else { return }
            if let context = self.context { self.placeholder.set(text.isEmpty ? [self.placeholderText] : [], context) }
            if !self.setting { onChange(text) }
        }
        self.placeholder.set([self.placeholderText], nil)
        self.child = ZStack(alignment: .topLeading) {
            editor.font(mono ? ChatUI.mono : ChatUI.callout)
            self.placeholder.padding(Inset(vertical: 2, horizontal: 4)).allowsHitTesting(false)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: Theme.current.radii.md))
        .border(.border, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.md))
    }

    private weak var context: UIContext?
    override func mount(_ context: UIContext) { self.context = context }
    override func unmount(_ context: UIContext) { self.context = nil }

    var text: String { self.document.string }

    func take(_ value: SideText, _ context: UIContext) {
        guard value.revision != self.revision else { return }
        self.revision = value.revision
        guard self.document.string != value.text else { return }
        self.setting = true
        self.document.setText(value.text)
        self.setting = false
        self.placeholder.set(value.text.isEmpty ? [self.placeholderText] : [], context)
    }
}

/// Pieces the panes share: a pane's header row, an empty state, colours by role, file icons, spinners.
enum SideUI {
    static func tone(_ tone: SideTone) -> float4 {
        switch tone {
        case "success": .success
        case "warning": .warning
        case "destructive": .destructive
        case "accent": .accent
        case "secondary": .secondaryLabel
        case "tertiary": .tertiaryLabel
        default: .label
        }
    }

    /// A pane's top row: a title (and a count), its actions on the right, a hairline under it.
    static func header(_ title: String, count: Int = 0, _ actions: [UIElement]) -> UIElement {
        VStack(spacing: 0) {
            HStack(spacing: 6) { () -> [UIElement] in
                var parts: [UIElement] = [Text(title).font(Theme.current.typography.headline).lineLimit(1)]
                if count > 0 { parts.append(Text("\(count)").font(ChatUI.footnote).foregroundColor(.secondaryLabel).monospacedDigit()) }
                parts.append(Spacer(minLength: 4))
                parts.append(contentsOf: actions)
                return parts
            }
            .padding(Inset(left: 12, top: 0, right: 8, bottom: 0))
            .frame(maxWidth: .infinity, minHeight: CodingSideMetrics.headerHeight, maxHeight: CodingSideMetrics.headerHeight)
            Divider()
        }
    }

    /// A symbol, a title and a line, centred, with a button under them.
    static func empty(_ symbol: String, _ title: String, message: String = "", button: UIElement? = nil) -> UIElement {
        VStack(alignment: .center, spacing: 8) { () -> [UIElement] in
            var parts: [UIElement] = [
                Spacer(),
                ChatUI.symbol(symbol, size: 24, color: .tertiaryLabel),
                Text(title).font(Theme.current.typography.headline).foregroundColor(.secondaryLabel).lineLimit(2),
            ]
            if !message.isEmpty {
                parts.append(Text(message).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil).frame(maxWidth: 300))
            }
            if let button { parts.append(button) }
            parts.append(Spacer())
            return parts
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A rail item's count.
    static var badgeFont: TextFont {
        var f = Theme.current.typography.footnote
        f.size = 9
        f.weight = .semibold
        return f
    }

    static func spinner(_ size: Float = 10) -> UIElement {
        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(size)
    }

    /// A flow run's or an agent's state: a spinner while it runs, else a mark.
    static func flowGlyph(_ status: String, size: CGFloat = 12) -> UIElement {
        switch status {
        case "running": return Self.spinner(Float(size) - 2)
        case "done": return ChatUI.symbol("checkmark.circle.fill", size: size, color: .success)
        case "cached": return ChatUI.symbol("arrow.uturn.backward.circle.fill", size: size, color: .success).help("Reused from the earlier run")
        case "failed": return ChatUI.symbol("xmark.circle.fill", size: size, color: .destructive)
        default: return ChatUI.symbol("stop.circle.fill", size: size, color: .secondaryLabel)
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var icons: [String: NSImage] = [:]

    /// The system's icon for a file's type (a folder's for folders), made once per type.
    static func fileIcon(_ path: String, folder: Bool = false) -> NSImage {
        let ext = folder ? "/" : (path as NSString).pathExtension.lowercased()
        return self.lock.withLock {
            if let image = self.icons[ext] { return image }
            let type: UTType = folder ? .folder : (UTType(filenameExtension: ext) ?? .data)
            let image = NSWorkspace.shared.icon(for: type)
            self.icons[ext] = image
            return image
        }
    }

    static func fileIconImage(_ path: String, folder: Bool = false, side: Float = 16) -> UIElement {
        Image(nsImage: Self.fileIcon(path, folder: folder)).resizable().frame(width: side, height: side)
    }

    /// A drag handle along an edge: `onDrag` gets the drag's translation, `onEnd` when it ends.
    static func handle(vertical: Bool, help: String, onDrag: @escaping (Float) -> Void, onEnd: @escaping () -> Void) -> UIElement {
        let handle = vertical
            ? EmptyElement().frame(width: 6).frame(maxHeight: .infinity)
            : EmptyElement().frame(height: 6).frame(maxWidth: .infinity)
        return handle
            .contentShape(.rect)
            .pointerStyle(vertical ? .columnResize : .rowResize)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in onDrag(vertical ? value.translation.x : value.translation.y) }
                .onEnded { _ in onEnd() })
            .help(help)
    }
}

/// A coding chat's right edge (docs/metalgraphics-migration-plan.md, phase 5.5): the pane the rail picked (Files,
/// Changes, Plans, Browser, Terminal, a flow run), at its own width with a handle on its left edge, and the rail. The
/// rail stays while the panel is hidden, so every pane is a click away. Each pane is made the first time it shows and
/// kept, so switching panes keeps their scroll and their native views. The app's bridge fills the chat's
/// `CodingSideModel`.
final class CodingSideColumn: SideView {
    private var panes: [String: UIElement] = [:]
    private let paneSlot: ChatSlot
    private let paneFrame: Frame
    private var box: UIElement?
    private var shown: (pane: String, width: Float)?
    /// While the handle is dragged: the width it started from.
    private var dragBase: Float = -1
    private var dragged: Float = -1

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        let paneSlot = ChatSlot()
        self.paneSlot = paneSlot
        self.paneFrame = Frame(width: chat.side.width) { paneSlot.frame(maxHeight: .infinity) }
        super.init(chat: chat, store: store)
        let handle = SideUI.handle(vertical: true, help: "Drag to change the side panel's width", onDrag: { [weak self] dx in
            self?.drag(dx)
        }, onEnd: { [weak self] in self?.endDrag() })
        let panel = ZStack(alignment: .leading) {
            self.paneFrame.frame(maxHeight: .infinity)
            handle
        }
        .background(.contentBackground)
        self.box = panel
        let rail = SideRail(chat: chat, store: store)
        self.child = HStack(spacing: 0) {
            self.outer
            Divider()
            rail
        }
        .frame(maxHeight: .infinity)
        .background(.contentBackground)
    }

    private let outer = ChatSlot()

    override var watched: [String] { ["pane", "width"] }

    override func refresh(_ context: UIContext) {
        let now = (pane: self.side.pane, width: self.side.width)
        if let s = self.shown, s.pane == now.pane, s.width == now.width { return }
        let old = self.shown
        self.shown = now
        if now.width != old?.width, self.dragBase < 0 { self.setWidth(now.width, context) }
        guard now.pane != old?.pane else { return }
        if now.pane.isEmpty {
            self.outer.set([], context)
            return
        }
        let pane = self.panes[now.pane] ?? self.make(now.pane)
        self.panes[now.pane] = pane
        self.paneSlot.set([pane], context)
        if old == nil || old!.pane.isEmpty, let box { self.outer.set([HStack(spacing: 0) { box; Divider() }], context) }
    }

    private func make(_ pane: String) -> UIElement {
        let element: UIElement
        switch pane {
        case "files": element = SideFilesPane(chat: self.chat, store: self.store)
        case "changes": element = SideChangesPane(chat: self.chat, store: self.store)
        case "plans": element = SidePlansPane(chat: self.chat, store: self.store)
        case "web": element = SideWebPane(chat: self.chat, store: self.store)
        case "terminal": element = SideTerminalPane(chat: self.chat, store: self.store)
        case "flow": element = SideFlowPane(chat: self.chat, store: self.store)
        default: element = EmptyElement()
        }
        return self.anchored("side-panel", element.frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    private func setWidth(_ width: Float, _ context: UIContext) {
        self.paneFrame.width = min(max(width, CodingSideMetrics.minWidth), CodingSideMetrics.maxWidth)
        context.invalidateLayout(of: self.paneFrame)
    }

    private func drag(_ dx: Float) {
        guard let context else { return }
        if self.dragBase < 0 { self.dragBase = self.paneFrame.width ?? self.side.width }
        // The handle is on the panel's left edge: dragging left widens it.
        let width = min(max(self.dragBase - dx, CodingSideMetrics.minWidth), CodingSideMetrics.maxWidth)
        self.dragged = width
        self.setWidth(width, context)
    }

    private func endDrag() {
        let width = self.dragged
        self.dragBase = -1
        self.dragged = -1
        guard width > 0 else { return }
        self.report("side.width", String(Int(width.rounded())))
    }
}

/// The rail: an icon per pane (with its count or a dot), the flow run's item while one is open, and show/hide at the
/// bottom. Clicking the pane that's shown hides the panel.
final class SideRail: SideView {
    private var shown: ([SideRailItem], String)?
    private let items = ChatSlot()
    private let toggle = ChatSlot()

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        super.init(chat: chat, store: store)
        self.child = self.anchored("side-rail", VStack(spacing: 2) {
            self.items
            Spacer(minLength: 8)
            self.toggle
        }
        .padding(Inset(vertical: 8, horizontal: 0))
        .frame(width: CodingSideMetrics.railWidth)
        .frame(maxHeight: .infinity))
    }

    override var watched: [String] { ["rail", "toggleHelp", "pane"] }

    override func refresh(_ context: UIContext) {
        let now = (self.side.rail, self.side.toggleHelp + "|" + self.side.pane)
        if let s = self.shown, s.0 == now.0, s.1 == now.1 { return }
        self.shown = now
        var parts: [UIElement] = []
        for item in now.0 {
            if item.id == "flow" { parts.append(Divider().frame(width: 20).padding(Inset(vertical: 4, horizontal: 0))) }
            parts.append(self.item(item))
        }
        self.items.set([VStack(spacing: 2) { () -> [UIElement] in parts }], context)
        let open = !self.side.pane.isEmpty
        let button = Button(action: { [weak self] in self?.ask("side/toggle") }) {
            ChatUI.symbol("sidebar.right", size: 13, color: open ? .accent : .secondaryLabel)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(open ? "Hide the Side Panel" : "Show the Side Panel")
        .help(self.side.toggleHelp)
        self.toggle.set([self.anchored("side-panel-toggle", button)], context)
    }

    private func item(_ item: SideRailItem) -> UIElement {
        let glyph: UIElement = item.flowStatus.isEmpty
            ? ChatUI.symbol(item.symbol, size: 13, color: item.selected ? .accent : .secondaryLabel)
            : SideUI.flowGlyph(item.flowStatus, size: 13)
        var face: UIElement = ZStack {
            glyph
        }
        .frame(width: 30, height: 30)
        .background(item.selected ? float4.accent.withAlpha(0.15) : float4.clear, in: .rect(cornerRadius: Theme.current.radii.sm))
        if !item.badge.isEmpty {
            let badge: UIElement = item.badge == "•"
                ? EmptyElement().frame(width: 6, height: 6).background(.accent, in: .circle).padding(Inset(left: 0, top: 4, right: 4, bottom: 0))
                : Text(item.badge).font(SideUI.badgeFont).monospacedDigit()
                    .foregroundColor(item.selected ? .accent : .secondaryLabel)
                    .padding(Inset(vertical: 0, horizontal: 4))
                    .frame(minWidth: 15, minHeight: 14)
                    .background(item.selected ? float4.accent.withAlpha(0.18) : float4.fill, in: .capsule)
                    .background(.contentBackground, in: .capsule)
            face = ZStack(alignment: .topTrailing) {
                face
                badge.padding(Inset(left: 0, top: 0, right: -4, bottom: 0))
            }
        }
        var cell: UIElement = face.frame(width: CodingSideMetrics.railWidth, height: 34)
        if item.selected {
            cell = cell.overlay(alignment: .leading) { Rectangle(.accent).frame(width: 2, height: 18).clipShape(.capsule) }
        }
        let tab = item.id
        let button = Button(action: { [weak self] in self?.ask("side/tab:" + tab) }) { cell }
            .buttonStyle(.plain)
            .accessibilityLabel(item.label)
            .help(item.help)
        return self.anchored("side-tab:" + item.id, button)
    }
}
