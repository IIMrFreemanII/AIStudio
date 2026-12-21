import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// The chat surface's sizes, as the SwiftUI chat had them.
public enum ChatSurfaceMetrics {
    /// The conversation's column.
    public static let columnWidth: Float = 808
    public static let inset: Float = 24
    public static let compactInset: Float = 12
    public static let headerHeight: Float = 44
    public static let thumbnail: Float = 64
    public static let toolImageHeight: Float = 120
    public static let chipHeight: Float = 26
    public static let ringSide: Float = 14
}

/// Building blocks the chat surface's parts share: buttons and menus from their specs, notices, chips, thumbnails,
/// and named controls (anchors). Public for the studios' parts of a chat (MGStudios' Studio agent panel).
public enum ChatUI {
    public static var footnote: TextFont { Theme.current.typography.footnote }
    public static var callout: TextFont { Theme.current.typography.callout }
    public static var body: TextFont { Theme.current.typography.body }
    public static var mono: TextFont { Theme.current.typography.monoSmall }

    public static func semibold(_ font: TextFont) -> TextFont {
        var f = font
        f.weight = .semibold
        return f
    }

    public static func medium(_ font: TextFont) -> TextFont {
        var f = font
        f.weight = .medium
        return f
    }

    /// An SF Symbol tinted by a role.
    public static func symbol(_ name: String, size: CGFloat = 11, color: float4 = .secondaryLabel) -> UIElement {
        Image(nsImage: ChatIcons.symbol(name, size: size)).renderingMode(.template).foregroundColor(color)
    }

    public static func tone(_ tone: ChatNotice.Tone) -> float4 {
        switch tone {
        case .warning: .warning
        case .secondary: .secondaryLabel
        case .accent: .accent
        case .destructive: .destructive
        }
    }

    /// A warning or a note: its symbol and its text, wrapping.
    public static func notice(_ notice: ChatNotice) -> UIElement {
        let color = Self.tone(notice.tone)
        let row = HStack(alignment: .top, spacing: 6) {
            Self.symbol(notice.symbol, size: 11, color: color).frame(width: 14, height: 14)
            Text(notice.text).font(Self.footnote).foregroundColor(color).lineLimit(nil)
            Spacer(minLength: 0)
        }
        return notice.help.isEmpty ? row : row.help(notice.help)
    }

    /// A button from its spec; it asks main to run its action.
    public static func button(_ spec: ChatButtonSpec, chat: String, store: ChatSurfaceStore) -> UIElement {
        let run: () -> Void = { [weak store] in store?.request(.invoke(chat, spec.action)) }
        let button: Button
        switch spec.style {
        case .icon:
            button = Button(action: run) { Self.symbol(spec.symbol, size: 11, color: .secondaryLabel) }
                .buttonStyle(.borderless)
        case .borderless:
            button = Button(action: run) {
                if !spec.symbol.isEmpty { Self.symbol(spec.symbol, size: 10) }
                Text(spec.title)
            }
            .buttonStyle(.borderless)
        case .bordered, .prominent:
            button = Button(action: run) {
                if !spec.symbol.isEmpty { Self.symbol(spec.symbol, size: 10, color: spec.style == .prominent ? .accentForeground : .label) }
                Text(spec.title)
            }
            .buttonStyle(spec.style == .prominent ? .borderedProminent : .bordered)
        }
        var element: UIElement = button.disabled(!spec.enabled).accessibilityLabel(spec.title)
        if !spec.help.isEmpty { element = element.help(spec.help) }
        if !spec.anchor.isEmpty { element = Self.anchored(spec.anchor, chat: chat, store: store, element) }
        return element
    }

    public static func buttons(_ specs: [ChatButtonSpec], chat: String, store: ChatSurfaceStore, spacing: Float = 8) -> UIElement {
        HStack(spacing: spacing) { () -> [UIElement] in
            specs.map { Self.button($0, chat: chat, store: store) }
        }
    }

    /// A menu's items from their specs, made each time it opens.
    public static func menuItems(_ entries: [ChatMenuEntry], chat: String, store: ChatSurfaceStore) -> [UIElement] {
        entries.map { entry -> UIElement in
            switch entry.kind {
            case .separator: return MenuSeparator()
            case .header: return MenuSectionHeader(entry.title)
            case .submenu:
                let children = entry.children
                return Submenu(entry.title) { Self.menuItems(children, chat: chat, store: store) }
            case .item:
                let action = entry.action
                return MenuItem(entry.title, checked: entry.checked, role: entry.destructive ? .destructive : nil,
                                disabled: !entry.enabled) { [weak store] in store?.request(.invoke(chat, action)) }
            }
        }
    }

    /// A menu button: its title, and the items when it opens.
    public static func menu(_ title: String, _ entries: [ChatMenuEntry], chat: String, store: ChatSurfaceStore, help: String = "") -> UIElement {
        let menu = Menu(title) { Self.menuItems(entries, chat: chat, store: store) }
        return help.isEmpty ? menu : menu.help(help)
    }

    /// A right-click menu over `element`.
    public static func contextMenu(_ element: UIElement, _ entries: [ChatMenuEntry], chat: String, store: ChatSurfaceStore) -> UIElement {
        guard !entries.isEmpty else { return element }
        return element.contextMenu { Self.menuItems(entries, chat: chat, store: store) }
    }

    /// A capsule chip: a symbol and a line of text.
    public static func chip(_ text: String, symbol: String = "") -> UIElement {
        HStack(spacing: 4) {
            if !symbol.isEmpty { Self.symbol(symbol, size: 9) }
            Text(text).font(Self.footnote).lineLimit(1)
        }
        .padding(Inset(vertical: 0, horizontal: 10))
        .frame(height: ChatSurfaceMetrics.chipHeight)
        .background(.fill, in: .capsule)
        .border(.border, width: 0.5, in: .capsule)
    }

    /// Pictures and videos as thumbnails, files as chips; a click opens the viewer, ✕ removes a pending one.
    public static func attachments(_ items: [ChatAttachmentSpec], chat: String, store: ChatSurfaceStore, height: Float = ChatSurfaceMetrics.thumbnail,
                            tool: Bool = false) -> UIElement {
        WrapStack(spacing: 6, lineSpacing: 6) { () -> [UIElement] in
            items.map { Self.attachment($0, chat: chat, store: store, height: height, tool: tool) }
        }
    }

    /// A tool's media is named `tool-image:`, `tool-video:` or `tool-model3d:`; a message's `attachment:`.
    public static func attachment(_ a: ChatAttachmentSpec, chat: String, store: ChatSurfaceStore, height: Float, tool: Bool = false) -> UIElement {
        let open: () -> Void = { [weak store] in if !a.action.isEmpty { store?.request(.invoke(chat, a.action)) } }
        var element: UIElement
        switch a.kind {
        case .file:
            element = HStack(spacing: 4) {
                Self.symbol("doc", size: 10)
                Text(a.name).font(Self.footnote).lineLimit(1)
                if !a.remove.isEmpty {
                    Button(action: { [weak store] in store?.request(.invoke(chat, a.remove)) }) { Image(icon: .xmark) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove Attachment")
                        .help("Remove")
                }
            }
            .padding(Inset(vertical: 0, horizontal: 8))
            .frame(height: ChatSurfaceMetrics.chipHeight)
            .background(.fill, in: .capsule)
            .onTapGesture(perform: open)
        case .image, .video, .model3D:
            let side = height
            let picture: UIElement
            if let image = NSImage(contentsOfFile: a.thumbnail) {
                picture = Image(nsImage: image).resizable().scaledToFill().frame(width: a.kind == .image && height > ChatSurfaceMetrics.thumbnail ? height * 1.5 : side, height: side)
                    .clipShape(.rect(cornerRadius: Theme.current.radii.md))
            } else {
                picture = Rectangle(.fill).frame(width: side, height: side).clipShape(.rect(cornerRadius: Theme.current.radii.md))
            }
            element = ZStack(alignment: .topTrailing) {
                ZStack {
                    picture
                    if a.kind == .video { Self.symbol("play.circle.fill", size: 20, color: .label) }
                    if a.kind == .model3D { Self.symbol("cube", size: 20, color: .label) }
                }
                .onTapGesture(perform: open)
                if !a.remove.isEmpty {
                    Button(action: { [weak store] in store?.request(.invoke(chat, a.remove)) }) { Image(icon: .xmark) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove Attachment")
                        .help("Remove")
                }
                if !a.copyMoves.isEmpty {
                    VStack {
                        Spacer()
                        HStack {
                            Button(a.copyMovesTitle) { [weak store] in store?.request(.invoke(chat, a.copyMoves)) }
                                .buttonStyle(.bordered)
                                .accessibilityLabel(a.copyMovesTitle)
                            Spacer()
                        }
                    }
                }
            }
        }
        if !a.help.isEmpty { element = element.help(a.help) }
        let prefix = !tool ? "attachment:" : a.kind == .model3D ? "tool-model3d:" : a.kind == .video ? "tool-video:" : "tool-image:"
        return Self.anchored(prefix + a.name, chat: chat, store: store, element)
    }

    /// Names a control for the Studio agent's pointer and the smoke checks: its frame is kept in the store while it
    /// is in the tree.
    public static func anchored(_ name: String, chat: String, store: ChatSurfaceStore, _ element: UIElement) -> UIElement {
        ChatAnchor(name: name, chat: chat, store: store, element)
    }
}

/// A named control's frame, written to the store while it is mounted (`ChatSurfaceStore.anchorFrame`).
final class ChatAnchor: SingleChildElement {
    let name: String
    let chat: String
    weak var store: ChatSurfaceStore?

    init(name: String, chat: String, store: ChatSurfaceStore, _ content: UIElement) {
        self.name = name
        self.chat = chat
        self.store = store
        super.init()
        let watched = content.onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }) {
            [weak self] frame in
            guard let self else { return }
            self.store?.setAnchor(self.name, chat: self.chat, frame: frame)
        }
        self.child = watched
    }

    override func unmount(_ context: UIContext) {
        self.store?.removeAnchor(self.name, chat: self.chat)
    }
}

/// A slot whose content is swapped as a whole: what the surface's parts use for "this, or nothing".
public final class ChatSlot: SingleChildElement {
    private let box = VStack(alignment: .leading, spacing: 0)
    public private(set) var current: [UIElement] = []

    public override init() {
        super.init()
        self.child = self.box
    }

    public func set(_ elements: [UIElement], _ context: UIContext?) {
        guard elements.count != self.current.count || zip(elements, self.current).contains(where: { $0 !== $1 }) else { return }
        self.current = elements
        if let context { self.box.replaceChildren(elements, context) } else { self.box.children = elements }
    }
}
