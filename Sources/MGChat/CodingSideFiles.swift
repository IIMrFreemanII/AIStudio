import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// The Files pane: the project's files as a tree (what the agent's `list_files` sees), a filter, and the open files
/// under it (`SideEditorArea`) with a handle between them. The arrow keys move through the tree, → and ← open and
/// close folders, ↩ opens a file.
final class SideFilesPane: SideView {
    private let filter: SideField
    private let rows: LazyVStack<SideFileRow>
    private let scroll: ScrollView
    private let list: ChatSlot
    private let body = ChatSlot()
    private let headerSlot = ChatSlot()
    private let treeFrame: Frame
    private lazy var editor = SideEditorArea(chat: self.chat, store: self.store, expanded: false)
    private var shownFiles: SideFilesData?
    private var shownRows: [SideFileRow] = []
    private var revealed = 0
    private var editing: Bool?
    private var dragBase: Float = -1
    private var dragged: Float = -1

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        let id = chat.id
        self.filter = SideField("Filter files", prompt: "Filter files") { [weak store] text in store?.request(.field(id, "files.filter", text)) }
        var rowMaker: ((SideFileRow) -> UIElement)?
        let rows = LazyVStack(alignment: .leading, spacing: 0, items: [SideFileRow]()) { row in rowMaker?(row) ?? EmptyElement() }
        self.rows = rows
        self.scroll = ScrollView { rows.padding(Inset(vertical: 4, horizontal: 0)).frame(maxWidth: .infinity, alignment: .leading) }
        let list = ChatSlot()
        self.list = list
        // No height: the tree takes the pane; with a file open under it, the tree's height.
        self.treeFrame = Frame(height: nil) { list.frame(maxWidth: .infinity, maxHeight: .infinity) }
        super.init(chat: chat, store: store)
        rowMaker = { [weak self] row in self?.row(row) ?? EmptyElement() }
        let keyed = self.scroll
            .focusable()
            .onKeyPress(.downArrow) { [weak self] in self?.ask("side/files:move:1"); return .handled }
            .onKeyPress(.upArrow) { [weak self] in self?.ask("side/files:move:-1"); return .handled }
            .onKeyPress(.rightArrow) { [weak self] in self?.ask("side/files:fold:open"); return .handled }
            .onKeyPress(.leftArrow) { [weak self] in self?.ask("side/files:fold:close"); return .handled }
            .onKeyPress(.return) { [weak self] in self?.ask("side/files:enter"); return .handled }
        self.listElement = keyed
        self.child = VStack(spacing: 0) {
            self.headerSlot
            self.filter.field.leadingIcon(.magnifier)
                .frame(maxWidth: .infinity)
                .padding(Inset(vertical: 6, horizontal: 10))
            self.body
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listElement: UIElement = EmptyElement()

    override var watched: [String] { ["files", "fileRows", "filter", "treeHeight"] }

    override func refresh(_ context: UIContext) {
        let files = self.side.files
        self.filter.take(self.side.filter, context)
        if files.refreshing != self.shownFiles?.refreshing || self.shownFiles == nil {
            let refresh: UIElement = files.refreshing
                ? SideUI.spinner().frame(width: 22, height: 22).help("Listing the files…")
                : self.icon("arrow.clockwise", "Refresh", help: "List the files again", action: "side/files:refresh")
            self.headerSlot.set([SideUI.header("Files", [
                refresh,
                self.icon("rectangle.compress.vertical", "Collapse All Folders", help: "Collapse all folders", action: "side/files:collapse"),
            ])], context)
        }
        let rows = self.side.fileRows
        if rows != self.shownRows {
            self.shownRows = rows
            self.rows.setItems(rows, context)
        }
        if files.empty != self.shownFiles?.empty || files.refreshing != self.shownFiles?.refreshing || self.shownFiles == nil {
            if files.empty.isEmpty {
                self.list.set([self.listElement], context)
            } else if files.refreshing && files.empty == "No project folder" {
                self.list.set([VStack { Spacer(); SideUI.spinner(14); Spacer() }.frame(maxWidth: .infinity, maxHeight: .infinity)], context)
            } else {
                self.list.set([SideUI.empty(files.emptySymbol, files.empty)], context)
            }
        }
        if files.editing != self.editing {
            self.editing = files.editing
            if files.editing {
                let handle = SideUI.handle(vertical: false, help: "Drag to share the pane between the files and the open file",
                                           onDrag: { [weak self] dy in self?.drag(dy) }, onEnd: { [weak self] in self?.endDrag() })
                self.treeFrame.height = self.side.treeHeight
                self.body.set([
                    self.treeFrame,
                    ZStack { Divider(); handle },
                    self.anchored("file-editor", self.editor.frame(maxWidth: .infinity, maxHeight: .infinity)),
                ], context)
            } else {
                // No height: the tree takes the pane.
                self.treeFrame.height = nil
                self.body.set([self.treeFrame], context)
            }
            context.invalidateLayout(of: self.treeFrame)
        }
        if self.dragBase < 0, files.editing, self.treeFrame.height != self.side.treeHeight {
            self.treeFrame.height = self.side.treeHeight
            context.invalidateLayout(of: self.treeFrame)
        }
        if files.revealRevision != self.revealed {
            self.revealed = files.revealRevision
            self.reveal(files.reveal, context)
        }
        self.shownFiles = files
    }

    /// Scrolls the tree, as little as it takes, to show the row.
    private func reveal(_ path: String, _ context: UIContext) {
        guard let index = self.shownRows.firstIndex(where: { $0.path == path }) else { return }
        let rowHeight: Float = 24
        let top = Float(index) * rowHeight + 4
        let shown = self.scroll.size.y
        let offset = self.scroll.offset.y
        guard shown > 0 else { return }
        if top < offset {
            self.scroll.scrollTo(offset: float2(0, top), context)
        } else if top + rowHeight > offset + shown {
            self.scroll.scrollTo(offset: float2(0, top + rowHeight - shown), context)
        }
    }

    private func drag(_ dy: Float) {
        guard let context else { return }
        if self.dragBase < 0 { self.dragBase = self.treeFrame.height ?? self.side.treeHeight }
        let height = max(100, self.dragBase + dy)
        self.dragged = height
        self.treeFrame.height = height
        context.invalidateLayout(of: self.treeFrame)
    }

    private func endDrag() {
        let height = self.dragged
        self.dragBase = -1
        self.dragged = -1
        guard height > 0 else { return }
        self.report("files.treeHeight", String(Int(height.rounded())))
    }

    private func row(_ row: SideFileRow) -> UIElement {
        let path = row.path
        let chevron: UIElement = row.folder
            ? Image(icon: row.open ? .chevronDown : .chevronRight).foregroundColor(.tertiaryLabel).frame(width: 10, height: 10)
            : EmptyElement().frame(width: 10, height: 10)
        let item = ListRow(selected: row.selected, height: 24, indent: Float(row.depth) * 14, spacing: 5, action: {}) {
            chevron
            SideUI.fileIconImage(row.path, folder: row.folder)
            Text(row.name).font(ChatUI.callout).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if !row.mark.isEmpty {
                Text(row.mark).font(ChatUI.semibold(ChatUI.mono)).foregroundColor(SideUI.tone(row.markTone))
            }
        }
        var element: UIElement = item
        if !row.folder {
            element = element.onTapGesture(count: 2) { [weak self] in self?.ask("side/files:pin:" + path) }
        }
        element = element.onTapGesture { [weak self] in self?.ask("side/files:click:" + path) }
            .help(row.path)
        element = ChatUI.contextMenu(element, row.menu, chat: self.id, store: self.store)
        return self.anchored("file-row:" + path, element)
    }
}

/// The open files: a strip of tabs (with Widen and Expand), and the active file below it: in the Files pane under the
/// tree, or, expanded, in place of the chat's transcript.
final class SideEditorArea: SideView {
    let expanded: Bool
    private let strip = ChatSlot()
    private let header = ChatSlot()
    private let bar = ChatSlot()
    private let content = ChatSlot()
    private var shown: SideEditorData?
    private var contentKey = ""
    private var markdown: MarkdownText?
    private let code = SideCodeHolder()

    init(chat: ChatSurfaceChat, store: ChatSurfaceStore, expanded: Bool) {
        self.expanded = expanded
        super.init(chat: chat, store: store)
        self.child = VStack(spacing: 0) {
            self.strip
            self.header
            self.bar
            self.content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override var watched: [String] { ["editor"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.editor
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        if old?.tabs != data.tabs || old?.widened != data.widened { self.strip.set([self.makeStrip(data)], context) }
        let p = data.preview
        let o = old?.preview
        if o?.title != p.title || o?.kind != p.kind || o?.source != p.source || o?.canReply != p.canReply || o?.mention != p.mention
            || o?.file != p.file || o == nil {
            self.header.set(p.kind.isEmpty ? [] : [self.makeHeader(p)], context)
        }
        if o?.bar != p.bar || o == nil {
            if let b = p.bar {
                self.bar.set([self.makeBar(b)], context)
            } else {
                self.bar.set([], context)
            }
        }
        let key = "\(p.kind)|\(p.file)|\(p.host)|\(p.source)|\(p.loading)|\(p.error)|\(p.kind == "image" ? p.revision : 0)"
        if key != self.contentKey {
            self.contentKey = key
            self.markdown = nil
            self.content.set([self.makeContent(p)], context)
        } else if let markdown = self.markdown, o?.markdown != p.markdown {
            markdown.setMarkdown(p.markdown, context)
        }
    }

    private func makeStrip(_ data: SideEditorData) -> UIElement {
        var tabs: [UIElement] = []
        for tab in data.tabs {
            let path = tab.path
            let dock = DockTab(tab.title, selected: tab.active, style: .document, isEdited: tab.dirty,
                               onSelect: { [weak self] in self?.ask("side/editor:select:" + path) },
                               onClose: { [weak self] in self?.ask("side/editor:close:" + path) })
            var element: UIElement = dock
                .onTapGesture(count: 2) { [weak self] in self?.ask("side/files:pin:" + path) }
                .help(tab.transient ? path + " (shown until another file opens: double-click or edit to keep it)"
                      : tab.deleted ? path + " (deleted)" : path)
            if tab.transient || tab.deleted { element = element.opacity(0.75) }
            tabs.append(self.anchored("file-tab:" + path, element))
        }
        var buttons: [UIElement] = []
        if !self.expanded {
            buttons.append(self.icon("arrow.left.and.right", data.widened ? "Restore Width" : "Widen",
                                     help: data.widened ? "Restore the side panel's width" : "Widen the side panel",
                                     action: "side/editor:widen", anchor: "files-widen"))
        }
        buttons.append(self.icon(self.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 self.expanded ? "Back to Chat" : "Expand",
                                 help: self.expanded ? "Back to the chat" : "Show the file in place of the chat",
                                 action: "side/editor:expand", anchor: "files-expand"))
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) { () -> [UIElement] in tabs }.padding(Inset(vertical: 0, horizontal: 6))
                }
                .frame(maxWidth: .infinity)
                HStack(spacing: 2) { () -> [UIElement] in buttons }
            }
            .padding(Inset(left: 0, top: 0, right: 8, bottom: 0))
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            Divider()
        }
    }

    private func makeHeader(_ p: SidePreviewData) -> UIElement {
        var parts: [UIElement] = [
            SideUI.fileIconImage(p.title),
            Text(p.title).font(ChatUI.medium(ChatUI.callout)).lineLimit(1).truncationMode(.middle),
            Spacer(minLength: 4),
        ]
        if p.kind == "markdown" {
            let picker = Picker("", selection: p.source ? "source" : "preview", onSelectionChange: { [weak self] tag in
                self?.ask((tag.base as? String) == "source" ? "side/editor:source" : "side/editor:rendered")
            }) {
                Text("Preview").tag("preview")
                Text("Source").tag("source")
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Markdown view")
            parts.append(picker.fixedSize())
        }
        if p.canReply {
            parts.append(self.anchored("editor-reply", self.button(ChatButtonSpec("Reply", action: "side/editor:reply", symbol: "arrowshape.turn.up.left",
                                                                                  help: "Reply to these lines in your message (⌘L)", style: .bordered))))
        }
        if p.mention {
            parts.append(self.icon("text.badge.plus", "Mention in Message", help: "Mention in the message", action: "side/editor:mention"))
        }
        parts.append(self.icon("arrow.up.forward.app", "Open in Default App", help: "Open in the default app", action: "side/editor:openDefault"))
        parts.append(self.icon("folder", "Reveal in Finder", help: "Reveal in Finder", action: "side/editor:reveal"))
        parts.append(self.icon("doc.on.doc", "Copy Path", help: "Copy the path", action: "side/editor:copyPath"))
        return VStack(spacing: 0) {
            HStack(spacing: 6) { () -> [UIElement] in parts }
                .padding(Inset(vertical: 0, horizontal: 10))
                .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
                .background(.controlBackground)
            Divider()
        }
    }

    private func makeBar(_ b: SideEditorBar) -> UIElement {
        let row = WrapStack(spacing: 8, lineSpacing: 6) { () -> [UIElement] in
            [Text(b.message).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)]
                + b.buttons.map { self.button($0) }
        }
        .padding(Inset(vertical: 6, horizontal: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.controlBackground)
        let element = VStack(spacing: 0) {
            row
            Divider()
        }
        return b.anchor.isEmpty ? element : self.anchored(b.anchor, element)
    }

    private func makeContent(_ p: SidePreviewData) -> UIElement {
        let url = URL(fileURLWithPath: p.file)
        if p.kind != "text" && !(p.kind == "markdown" && p.source) { self.code.show(nil) }
        switch p.kind {
        case "":
            return EmptyElement().frame(maxWidth: .infinity, maxHeight: .infinity)
        case "missing":
            return SideUI.empty("questionmark.folder", "File not found", message: p.file)
        case "image":
            let texture = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                .flatMap { ImageManager.shared.texture(for: $0) }
            return ImageViewer(p.title, image: texture).padding(12)
        case "video", "audio":
            return MediaPlayer(p.title, url: url, kind: p.kind == "video" ? .video : .audio).padding(8)
        case "model3d":
            // The app's 3D viewport, kept on this file by its bridge.
            return Model3DPane(id: p.host)
        case "markdown" where !p.source:
            let markdown = MarkdownText(p.markdown)
            self.markdown = markdown
            return ScrollView {
                markdown.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            if !p.error.isEmpty { return SideUI.empty("doc.questionmark", "Can't show this file", message: p.error) }
            if p.loading { return VStack { Spacer(); SideUI.spinner(14); Spacer() }.frame(maxWidth: .infinity, maxHeight: .infinity) }
            if let sync = self.chat.code(p.host) {
                // The file's editor, kept by its sync: its history and place survive this pane being made again.
                self.code.show(sync.editorView())
                return self.anchored("code-editor", self.code.frame(maxWidth: .infinity, maxHeight: .infinity))
            }
            self.code.show(nil)
            guard !p.host.isEmpty, let host = self.chat.host(p.host) else { return EmptyElement() }
            return NativeView(host).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
