import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import QuartzCore

/// A kept chat behind the one in front: hidden (not drawn, not hit) and frozen, so the window's layout passes skip it
/// (a replaced block anywhere lays the window out again, and a hidden element is still laid out). Its size is the last
/// one; shown again, it is laid out for the space it has then.
final class ChatKeepAlive: SingleChildElement {
    private(set) var frozen = false
    private var lastSize: float2 = .zero

    init(_ content: UIElement) {
        super.init()
        self.child = content
    }

    override func calcSize(_ proposal: ProposedSize) -> float2 {
        if self.frozen { return self.lastSize }
        self.lastSize = self.child?.layoutSize(proposal) ?? .zero
        return self.lastSize
    }

    override func calcPosition(_ position: float2) {
        guard !self.frozen else { return }
        self.child?.layoutPosition(position)
    }

    func setKept(_ kept: Bool, _ context: UIContext?) {
        guard kept != self.frozen else { return }
        self.frozen = kept
        if let context {
            self.setHidden(kept, context)
            if !kept { context.invalidateLayout(of: self) }
        } else if kept {
            _ = self.hidden()
        }
    }
}

/// A place in the window that shows chats: the Centre keeps the last few built and mounted, hidden behind the one in
/// front (not drawn, not hit), so a switch to one of them builds nothing; the Graph Helper's column shows one.
public final class ChatSlotView: SingleChildElement {
    let slot: ChatSlotModel
    let store: ChatSurfaceStore
    let compact: Bool
    private let stack = ZStack(alignment: .topLeading)
    private var surfaces: [String: ChatSurface] = [:]
    private var boxes: [String: ChatKeepAlive] = [:]
    private var order: [String] = []
    private var front = ""
    private weak var context: UIContext?

    public init(slot: ChatSlotModel, store: ChatSurfaceStore = .shared, compact: Bool = false) {
        self.slot = slot
        self.store = store
        self.compact = compact
        super.init()
        self.child = self.stack.frame(maxWidth: .infinity, maxHeight: .infinity)
        self.rebuild(nil)
    }

    /// The surface of a chat it holds now.
    public func surface(_ id: String) -> ChatSurface? { self.surfaces[id] }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.slot.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.rebuild(context) }

    public override func unmount(_ context: UIContext) {
        self.slot.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.rebuild(context)
    }

    private func rebuild(_ context: UIContext?) {
        let started = CACurrentMediaTime()
        let front = self.slot.front
        var kept = self.slot.kept.filter { !$0.isEmpty }
        if !front.isEmpty, !kept.contains(front) { kept.insert(front, at: 0) }
        // Oldest first under the front one; their order in the stack does not change as the front one does.
        let order = self.order.filter { kept.contains($0) } + kept.filter { !self.order.contains($0) }
        for id in order where self.surfaces[id] == nil {
            let surface = ChatSurface(chat: self.store.chat(id), store: self.store, compact: self.compact)
            self.surfaces[id] = surface
            self.boxes[id] = ChatKeepAlive(surface)
        }
        for id in self.surfaces.keys where !order.contains(id) {
            self.surfaces[id] = nil
            self.boxes[id] = nil
        }
        let changed = order != self.order
        self.order = order
        let elements: [UIElement] = order.compactMap { self.boxes[$0] }
        if let context {
            // Shown first, then hidden: the one coming in front is laid out in the same pass as the change.
            self.boxes[front]?.setKept(false, context)
            if changed { self.stack.replaceChildren(elements, context) }
            for (id, box) in self.boxes where id != front { box.setKept(true, context) }
        } else {
            self.stack.children = elements
            for (id, box) in self.boxes where id != front { box.setKept(true, nil) }
        }
        let came = front != self.front
        self.front = front
        if came, let surface = self.surfaces[front] {
            surface.focusComposer()
            if let context { ChatPerfProbe.shared.measureFrame("front:" + front, before: CACurrentMediaTime() - started, context) }
        }
    }
}

/// The Graph Helper's column (or the prompt dock's): its title row and buttons over the chat, compact.
public final class ChatHelperColumn: SingleChildElement {
    let slot: ChatSlotModel
    let store: ChatSurfaceStore
    private let titleRow = ChatSlot()
    private weak var context: UIContext?
    private var shown: (String, String, [ChatButtonSpec])?

    public init(store: ChatSurfaceStore = .shared) {
        self.slot = store.helper
        self.store = store
        super.init()
        self.child = VStack(spacing: 0) {
            self.titleRow
            Divider()
            ChatSlotView(slot: store.helper, store: store, compact: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.contentBackground)
        self.refresh(nil)
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.slot.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.refresh(context) }

    public override func unmount(_ context: UIContext) {
        self.slot.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh(self.context) }

    private func refresh(_ context: UIContext?) {
        let now = (self.slot.title, self.slot.symbol, self.slot.buttons)
        if let s = self.shown, s.0 == now.0, s.1 == now.1, s.2 == now.2 { return }
        self.shown = now
        let store = self.store
        let row = HStack(spacing: 6) { () -> [UIElement] in
            [ChatUI.symbol(now.1, size: 12, color: .accent),
             Text(now.0).font(Theme.current.typography.headline).lineLimit(1),
             Spacer()] + now.2.map { ChatUI.button($0, chat: "", store: store) }
        }
        .padding(Inset(vertical: 0, horizontal: 10))
        .frame(height: 34)
        self.titleRow.set([row], context)
    }
}

/// The chats' full-window media viewer: a picture (zoom, pan) or a video or sound, its title and place, and the arrows
/// to the others. Over everything in the window, hiding the native views under it (the window's tree does).
public final class ChatViewerView: SingleChildElement {
    let viewer: ChatViewerModel
    let store: ChatSurfaceStore
    private let slot = ChatSlot()
    private weak var context: UIContext?
    private var shown: (Bool, [ChatMediaItem], Int, [ChatButtonSpec], String, ChatViewerPreview)?
    private let code = SideCodeHolder()

    public init(store: ChatSurfaceStore = .shared) {
        self.viewer = store.viewer
        self.store = store
        super.init()
        self.child = self.slot
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.viewer.__observers(named: "*").add(self, token: 0)
    }

    public override func onMount(_ context: UIContext) { self.refresh(context) }

    public override func unmount(_ context: UIContext) {
        self.viewer.__observers(named: "*").remove(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    private func refresh(_ context: UIContext) {
        let now = (self.viewer.shown, self.viewer.items, self.viewer.index, self.viewer.buttons, self.viewer.status, self.viewer.preview)
        if let s = self.shown, s.0 == now.0, s.1 == now.1, s.2 == now.2, s.3 == now.3, s.4 == now.4, s.5 == now.5 { return }
        self.shown = now
        guard now.0, now.2 >= 0, now.2 < now.1.count else {
            self.code.show(nil)
            self.slot.set([], context)
            return
        }
        let item = now.1[now.2]
        let store = self.store
        let media: UIElement
        switch item.kind {
        case .image:
            let texture = NSImage(contentsOfFile: item.path)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                .flatMap { ImageManager.shared.texture(for: $0) }
            media = ImageViewer("Chat Viewer", image: texture).padding(Inset(left: 40, top: 56, right: 40, bottom: 40))
        case .video:
            media = MediaPlayer("Chat Viewer", url: URL(fileURLWithPath: item.path), autoplay: true).padding(Inset(left: 40, top: 56, right: 40, bottom: 40))
        case .model3D:
            // The app's 3D viewport (MGSurfaces' viewer "chat-viewer", which the app's bridge keeps on this file).
            media = Model3DPane(id: "chat-viewer").padding(Inset(left: 40, top: 56, right: 40, bottom: 40))
        case .file:
            // Text or code in the read-only editor, Markdown rendered, a PDF or anything else in a native view (on top:
            // nothing is over the viewer).
            let preview = now.5
            let inset = Inset(left: 40, top: 56, right: 40, bottom: 40)
            if preview.kind == "code", let sync = store.chat("viewer").code("preview") {
                self.code.show(sync.editorView())
                media = ChatUI.anchored("viewer-code", chat: "viewer", store: store, self.code).padding(inset)
            } else if preview.kind == "markdown" {
                media = ScrollView {
                    MarkdownText(preview.markdown).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(inset)
            } else if preview.kind == "native", let host = store.chat("viewer").host("preview") {
                media = NativeView(host).padding(inset)
            } else {
                media = Text(item.title).foregroundColor(.secondaryLabel)
            }
        }
        if item.kind != .file || now.5.kind != "code" { self.code.show(nil) }
        let count = now.1.count
        let bar = HStack(spacing: 10) {
            Text(item.title).font(Theme.current.typography.headline).lineLimit(1)
            if count > 1 { Text("\(now.2 + 1) of \(count)").foregroundColor(.secondaryLabel) }
            Spacer()
            if !now.4.isEmpty {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(10)
                ChatUI.anchored("viewer-upscale-progress", chat: "viewer", store: store,
                                Text(now.4).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1))
            }
            ChatUI.buttons(now.3, chat: "viewer", store: store)
            if count > 1 {
                Button(action: { [weak store] in store?.request(.viewerStep(-1)) }) { Image(icon: .chevronLeft).frame(width: 22, height: 22) }
                    .buttonStyle(.borderless)
                    .disabled(now.2 == 0)
                    .accessibilityLabel("Previous")
                    .help("Previous (←)")
                Button(action: { [weak store] in store?.request(.viewerStep(1)) }) { Image(icon: .chevronRight).frame(width: 22, height: 22) }
                    .buttonStyle(.borderless)
                    .disabled(now.2 == count - 1)
                    .accessibilityLabel("Next")
                    .help("Next (→)")
            }
            Button("Close") { [weak store] in store?.request(.viewerClose) }
                .buttonStyle(.bordered)
                .help("Close the viewer (esc)")
        }
        .padding(Inset(vertical: 10, horizontal: 16))
        let page = ZStack(alignment: .top) {
            EmptyElement()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.windowBackground)
                .contentShape(.rect)
                .onTap { _ in }
            media.frame(maxWidth: .infinity, maxHeight: .infinity)
            bar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onKeyPress(.escape) { [weak store] in
            store?.request(.viewerClose)
            return .handled
        }
        self.slot.set([page], context)
    }
}
