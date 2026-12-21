import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// The Browser tab: back, forward, reload (or stop), the address, open in the default browser and a menu, the page's
/// progress, and the page: the chat's `WKWebView`, kept by its `ChatWebPage`, in a native view.
final class SideWebPane: SideView {
    private let address: SideField
    private let buttons = ChatSlot()
    private let trailing = ChatSlot()
    private let progress = ChatSlot()
    private let page = ChatSlot()
    private let fieldBox = ChatSlot()
    private var shown: SideWebData?
    private var pageKey = ""

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        let id = chat.id
        self.address = SideField("Address", prompt: "Enter a web address") { [weak store] text in store?.request(.field(id, "web.address", text)) }
        super.init(chat: chat, store: store)
        let field = self.address.field.onSubmit { [weak store] in store?.request(.invoke(id, "side/web:go")) }
        self.fieldElement = field
        self.child = self.anchored("web-pane", VStack(spacing: 0) {
            HStack(spacing: 2) {
                self.buttons
                self.fieldBox.frame(maxWidth: .infinity).padding(Inset(vertical: 0, horizontal: 4))
                self.trailing
            }
            .padding(Inset(vertical: 0, horizontal: 8))
            .frame(maxWidth: .infinity, minHeight: CodingSideMetrics.headerHeight, maxHeight: CodingSideMetrics.headerHeight)
            ZStack(alignment: .topLeading) {
                Divider()
                self.progress
            }
            self.page.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    private var fieldElement: UIElement = EmptyElement()

    override var watched: [String] { ["web", "address"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.web
        self.address.take(self.side.address, context)
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        if old?.canBack != data.canBack || old?.canForward != data.canForward || old?.loading != data.loading || old?.hasURL != data.hasURL || old == nil {
            self.buttons.set([HStack(spacing: 2) {
                self.icon("chevron.left", "Back", help: "Back", action: "side/web:back", enabled: data.canBack)
                self.icon("chevron.right", "Forward", help: "Forward", action: "side/web:forward", enabled: data.canForward)
                self.icon(data.loading ? "xmark" : "arrow.clockwise", data.loading ? "Stop" : "Reload",
                          help: data.loading ? "Stop" : "Reload", action: data.loading ? "side/web:stop" : "side/web:reload", enabled: data.hasURL)
            }], context)
            self.trailing.set([HStack(spacing: 2) {
                self.icon("safari", "Open in Safari", help: "Open in your default browser", action: "side/web:openDefault", enabled: data.hasURL)
                Menu("More", items: { [weak self] in
                    self?.menuItems([
                        ChatMenuEntry.item("Copy Link", "side/web:copyLink", enabled: data.hasURL),
                        ChatMenuEntry.item("Actual Size", "side/web:actualSize", enabled: data.hasURL),
                        .separator,
                        ChatMenuEntry.item("Close Page", "side/web:close"),
                    ]) ?? []
                })
                .help("More")
            }], context)
        }
        if old?.icon != data.icon || old?.addressError != data.addressError || old == nil {
            var field = self.fieldElement
            if data.addressError {
                field = field.overlay { EmptyElement().border(.destructive.withAlpha(0.7), width: 1, in: .rect(cornerRadius: Theme.current.radii.md)).allowsHitTesting(false) }
            }
            self.fieldBox.set([self.anchored("web-address", HStack(spacing: 6) {
                ChatUI.symbol(data.icon, size: 10, color: .secondaryLabel)
                field
            })], context)
        }
        if old?.loading != data.loading || old?.progress != data.progress || old == nil {
            if data.loading {
                let fraction = max(0.08, min(data.progress, 1))
                self.progress.set([GeometryReader { proxy in
                    Rectangle(.accent).frame(width: proxy.size.x * fraction, height: 2)
                }
                .frame(height: 2)], context)
            } else {
                self.progress.set([], context)
            }
        }
        let key = "\(data.host)|\(data.hasURL)|\(data.error)"
        if key != self.pageKey {
            self.pageKey = key
            var layers: [UIElement] = []
            if !data.hasURL {
                layers.append(SideUI.empty("globe", "Open a web page",
                                           message: "Type an address above (localhost:3000 works too), or click a link in the chat. ⌘-click a link to open it in your default browser instead."))
            } else if !data.error.isEmpty {
                layers.append(VStack(alignment: .center, spacing: 10) {
                    SideUI.empty("exclamationmark.triangle", "Couldn't open the page", message: data.error).frame(maxHeight: 220)
                    self.button(ChatButtonSpec("Try Again", action: "side/web:reload"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity))
            } else if let host = self.chat.host(data.host) {
                layers.append(NativeView(host).frame(maxWidth: .infinity, maxHeight: .infinity))
            }
            self.page.set(layers, context)
        }
    }
}

/// The Terminal tab: the chat's terminals as tabs (+ for another), Add to Chat and Clear, and the shown terminal (its
/// SwiftTerm view, kept by its `TerminalSession`, in a native view). A shell that exited leaves its text and Restart.
final class SideTerminalPane: SideView {
    private let bar = ChatSlot()
    private let body = ChatSlot()
    private var shown: SideTerminalData?

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        super.init(chat: chat, store: store)
        self.child = self.anchored("terminal-pane", VStack(spacing: 0) {
            self.bar
            Divider()
            self.body.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    override var watched: [String] { ["terminal"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.terminal
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        if old?.tabs != data.tabs || old == nil {
            var tabs: [UIElement] = []
            for (i, t) in data.tabs.enumerated() {
                let id = t.id
                let tab = DockTab(t.title, selected: t.active, style: .document,
                                  onSelect: { [weak self] in self?.ask("side/terminal:select:" + id) },
                                  onClose: { [weak self] in self?.ask("side/terminal:close:" + id) })
                let dot = EmptyElement().frame(width: 6, height: 6).background(t.running ? float4.success : float4.tertiaryLabel, in: .circle)
                tabs.append(self.anchored("terminal-tab:\(i + 1)", HStack(spacing: 4) { dot; tab }.help(t.help)))
            }
            var trailing: [UIElement] = []
            if data.tabs.contains(where: \.active) {
                trailing.append(self.anchored("terminal-add", self.button(ChatButtonSpec("Add to Chat", action: "side/terminal:add", symbol: "arrowshape.turn.up.left",
                                                                                       help: "Quote the selection (or the last lines) in your message", style: .borderless))))
                trailing.append(self.icon("eraser", "Clear", help: "Clear the terminal", action: "side/terminal:clear"))
            }
            self.bar.set([HStack(spacing: 4) { () -> [UIElement] in
                [ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) { () -> [UIElement] in tabs }
                },
                 self.icon("plus", "New Terminal", help: "Open another terminal", action: "side/terminal:new", anchor: "terminal-new"),
                 Spacer(minLength: 4)] + trailing
            }
            .padding(Inset(vertical: 0, horizontal: 8))
            .frame(maxWidth: .infinity, minHeight: CodingSideMetrics.headerHeight, maxHeight: CodingSideMetrics.headerHeight)], context)
        }
        if old?.host != data.host || old?.exited != data.exited || old == nil {
            if data.host.isEmpty {
                self.body.set([SideUI.empty("terminal", "No terminal", message: "A shell in this chat's project folder.",
                                            button: self.anchored("terminal-empty-new", self.button(ChatButtonSpec("New Terminal", action: "side/terminal:new"))))], context)
            } else {
                var parts: [UIElement] = []
                if let host = self.chat.host(data.host) {
                    parts.append(NativeView(host).padding(Inset(left: 6, top: 4, right: 0, bottom: 0)).frame(maxWidth: .infinity, maxHeight: .infinity))
                }
                if !data.exited.isEmpty {
                    parts.append(Divider())
                    parts.append(HStack(spacing: 8) {
                        Text(data.exited).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                        Spacer(minLength: 0)
                        self.anchored("terminal-restart", self.button(ChatButtonSpec("Restart", action: "side/terminal:restart", help: "Start the shell again")))
                    }
                    .padding(Inset(vertical: 6, horizontal: 10)))
                }
                self.body.set([VStack(spacing: 0) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, maxHeight: .infinity)], context)
            }
        }
    }
}
