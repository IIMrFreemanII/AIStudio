import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import CodeEditing
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import Observation
import PDFKit
import QuickLookUI

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the MetalGraphics chats (MGChat's `ChatSurface`s) in step with the chats, on main
/// (docs/metalgraphics-migration-plan.md, phase 5.4): which chats the
/// Centre keeps and which one is in front, the Graph Helper's column (or the prompt dock), and the media viewer. Each
/// chat on a surface has a `ChatMirror` that writes what it shows; what the surfaces ask comes back here.
@MainActor
package final class ChatBridge {
    package static var current: ChatBridge?
    private weak var app: AppModel?
    package let store: ChatSurfaceStore
    private var window: MainWindowModel { MainWindowStore.shared.model }
    private(set) var mirrors: [UUID: ChatMirror] = [:]
    private var placesPending = false
    private var anchorNames: Set<String> = []
    /// A streaming reply's clocks (the status line, a running step) move on once a second.
    private var ticker: Timer?
    private var viewerActions: [String: @MainActor () -> Void] = [:]
    /// The chat last in front, for `ChatMirror.cameToFront`.
    private var shownFront: UUID?
    private var activeObserver: NSObjectProtocol?
    private var previewURL: URL?
    /// The viewer's text file, read-only, shown in the tree's code editor.
    private var previewBuffer: FileBuffer?
    /// Chats on a surface of their own (the 3D object's workspace, the Studio agent's panel), and the views of those
    /// drawn in a host of their own.
    private var extras: [UUID: ChatDocument] = [:]
    private var extraViews: [String: WeakView] = [:]
    final class WeakView { weak var view: NSView?; init(_ v: NSView) { self.view = v } }

    @discardableResult package static func ensure(model: AppModel) -> ChatBridge {
        if let current { return current }
        let bridge = ChatBridge(model: model)
        current = bridge
        return bridge
    }

    package init(model: AppModel, store: ChatSurfaceStore = .shared) {
        self.app = model
        self.store = store
        let windowStore = MainWindowStore.shared
        windowStore.setPanel("chat-centre") { ChatSlotView(slot: store.centre, store: store) }
        windowStore.setPanel("chat-helper") { ChatHelperColumn(store: store) }
        windowStore.setPanel("chat-viewer") { ChatViewerView(store: store) }
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        ChatParts.register(store)
        store.setAnchorObserver { [weak self] name in
            DispatchQueue.main.async { self?.register(name) }
        }
        // Back in the app: the chats on screen look at their repository again (edits made in other apps).
        self.activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let helper = UUID(uuidString: self.store.helper.front)
                for case let id? in [self.shownFront, helper] { self.mirrors[id]?.appBecameActive(front: id == self.shownFront) }
            }
        }
        self.places()
    }

    var chats: ChatsModel? { self.app?.chatsModel }

    // MARK: Where chats show

    private func schedulePlaces() {
        guard !self.placesPending else { return }
        self.placesPending = true
        DispatchQueue.main.async {
            self.placesPending = false
            self.places()
        }
    }

    /// The Centre's chats and the helper's, and the viewer: again on any change to them.
    package func places() {
        guard let app else { return }
        struct Places {
            var front: UUID?
            var kept: [UUID] = []
            var helper: ChatDocument?
            var dock = false
            var viewer: ChatViewerItem?
        }
        let p = withObservationTracking { () -> Places in
            var p = Places()
            p.front = app.activeChatID
            p.kept = app.keptChats.map(\.id)
            let helperShown = app.workflowInFront
                && ((app.promptDock.map { $0.workflowID == app.activeTabID } ?? false) || app.showHelper)
            if helperShown {
                if let dock = app.promptDock, dock.workflowID == app.activeTabID {
                    p.helper = dock
                    p.dock = true
                } else {
                    p.helper = app.existingHelper(app.active)
                }
            }
            p.viewer = app.chatViewer
            _ = app.chats.count
            return p
        } onChange: { [weak self] in
            Task { @MainActor in self?.schedulePlaces() }
        }
        if p.helper == nil, app.workflowInFront, app.showHelper, app.promptDock?.workflowID != app.activeTabID {
            // The column shows the tab's helper: made on first use, as the SwiftUI panel did.
            DispatchQueue.main.async { [weak app] in
                guard let app else { return }
                app.ensureHelper(app.active)
            }
        }
        let keptIDs = p.front.map { f in [f] + p.kept.filter { $0 != f } } ?? []
        var wanted: [UUID: ChatDocument] = [:]
        for id in keptIDs { if let doc = app.chats.first(where: { $0.id == id }) { wanted[id] = doc } }
        if let helper = p.helper { wanted[helper.id] = helper }
        for (id, doc) in self.extras { wanted[id] = doc }
        // Mirrors for the chats on a surface; the others go.
        for (id, mirror) in self.mirrors where wanted[id] == nil || wanted[id] !== mirror.doc {
            mirror.detach()
            self.mirrors[id] = nil
            self.store.drop(id.uuidString)
        }
        for (id, doc) in wanted where self.mirrors[id] == nil {
            let mirror = ChatMirror(doc: doc, app: app, bridge: self, compact: id == p.helper?.id && !keptIDs.contains(id))
            self.mirrors[id] = mirror
            mirror.mirror()
        }
        let centre = self.store.centre
        put(centre, \.front, p.front?.uuidString ?? "")
        put(centre, \.kept, keptIDs.map(\.uuidString))
        let helper = self.store.helper
        put(helper, \.front, p.helper?.id.uuidString ?? "")
        if let doc = p.helper {
            if p.dock {
                put(helper, \.title, doc.title)
                put(helper, \.symbol, "wand.and.stars")
                put(helper, \.buttons, [ChatButtonSpec("Close", action: "dock:close", symbol: "xmark", help: "Close the engine chat (it stays in Prompt chats)", style: .icon)])
            } else {
                put(helper, \.title, "Graph Helper")
                put(helper, \.symbol, "wand.and.sparkles")
                var buttons: [ChatButtonSpec] = []
                if !doc.transcript.turns.isEmpty, !doc.isStreaming {
                    buttons.append(ChatButtonSpec("New Helper Conversation", action: "helper:new", symbol: "square.and.pencil",
                                                  help: "Start over with a new helper conversation (this one stays in Chats)", style: .icon))
                }
                buttons.append(ChatButtonSpec("Hide the Graph Helper", action: "helper:close", symbol: "xmark", help: "Hide the graph helper (⇧⌘H)", style: .icon))
                put(helper, \.buttons, buttons)
            }
        }
        // Back in front (or in front for the first time): look at the repository again, and tell the host (a
        // character chat marks itself read), as SwiftUI's chat did when it came to the front.
        if p.front != self.shownFront {
            self.shownFront = p.front
            if let id = p.front, let mirror = self.mirrors[id] { mirror.cameToFront() }
        }
        let windowModel = self.window
        put(windowModel, \.chatInFront, p.front != nil)
        put(windowModel, \.helperChat, p.helper != nil)
        self.mirrorViewer(p.viewer)
        self.updateTicker()
    }

    // MARK: Chats in SwiftUI views

    /// A chat's surface came on screen in a SwiftUI view: it is mirrored while there.
    package func attach(_ doc: ChatDocument) {
        self.extras[doc.id] = doc
        self.places()
    }

    package func detach(_ doc: ChatDocument) {
        self.extras[doc.id] = nil
        self.extraViews[doc.id.uuidString] = nil
        self.places()
    }

    package func attachView(_ view: NSView, chat doc: ChatDocument) {
        self.extraViews[doc.id.uuidString] = WeakView(view)
    }

    // MARK: The viewer

    private func mirrorViewer(_ item: ChatViewerItem?) {
        let viewer = self.store.viewer
        guard let item else {
            Viewer3DBridge.current?.show(nil, in: Viewer3DBridge.chatViewer)
            put(viewer, \.shown, false)
            put(self.window, \.chatViewerShown, false)
            self.showPreview(nil)
            return
        }
        let items = item.urls.enumerated().map { i, url -> ChatMediaItem in
            let ext = url.pathExtension.lowercased()
            let kind: ChatAttachmentSpec.Kind = ["mp4", "mov", "m4v", "webm"].contains(ext) ? .video
                : ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"].contains(ext) ? .image
                : ["glb", "usdz"].contains(ext) ? .model3D : .file
            return ChatMediaItem(path: url.path, title: item.titles?.chatElement(i) ?? url.lastPathComponent, kind: kind)
        }
        if let chats = self.chats {
            let (status, buttons) = ChatFacts.viewerActions(chats, item)
            self.viewerActions = [:]
            put(viewer, \.buttons, buttons.enumerated().map { i, b in
                let name = "viewer:\(i):\(b.title)"
                self.viewerActions[name] = b.action
                return ChatButtonSpec(b.title, action: name, symbol: b.symbol, help: b.help, style: .borderless, anchor: b.anchor)
            })
            put(viewer, \.status, status)
        }
        // A 3D model shows in the tree's viewer; a text file or a PDF in the app's own preview.
        let current = item.urls.indices.contains(item.index) ? item.urls[item.index] : nil
        let kind = items.indices.contains(item.index) ? items[item.index].kind : .image
        Viewer3DBridge.current?.show(kind == .model3D ? current : nil, in: Viewer3DBridge.chatViewer)
        self.showPreview(kind == .file ? current : nil)
        put(viewer, \.items, items)
        put(viewer, \.index, min(max(item.index, 0), max(items.count - 1, 0)))
        put(viewer, \.shown, true)
        put(self.window, \.chatViewerShown, true)
    }

    /// A file that isn't media, in the viewer: text or code read-only in the tree's code editor, Markdown rendered, a PDF
    /// in `PDFView`, anything else through Quick Look.
    private func showPreview(_ url: URL?) {
        guard url != self.previewURL else { return }
        self.previewURL = url
        let chat = self.store.chat("viewer")
        chat.setHost("preview", nil)
        chat.setCode("preview", nil)
        self.previewBuffer?.close()
        self.previewBuffer = nil
        var preview = ChatViewerPreview()
        preview.revision = self.store.viewer.preview.revision + 1
        guard let url else {
            put(self.store.viewer, \.preview, preview)
            return
        }
        switch PreviewKind.of(url) {
        case .text, .markdown:
            let markdown = PreviewKind.of(url) == .markdown
            let buffer = FileBuffer(url: url, relPath: nil, editable: false, watch: false)
            self.previewBuffer = buffer
            Task { @MainActor [weak self] in
                await buffer.load()
                guard let self, self.previewBuffer === buffer else { return }
                var shown = preview
                if markdown {
                    shown.kind = "markdown"
                    shown.markdown = buffer.text
                } else if buffer.loadError == nil {
                    let sync = SideCodeBridge.sync(for: buffer)
                    SideCodeBridge.update(buffer, path: "", replies: false)
                    chat.setCode("preview", sync)
                    shown.kind = "code"
                }
                put(self.store.viewer, \.preview, shown)
            }
        case .pdf:
            let view = PDFView()
            view.autoScales = true
            view.displayMode = .singlePageContinuous
            view.backgroundColor = .clear
            view.document = PDFDocument(url: url)
            chat.setHost("preview", NativeViewHost(view, label: "PDF", scrolling: .view))
            preview.kind = "native"
        default:
            let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
            view.autostarts = true
            view.previewItem = url as NSURL
            chat.setHost("preview", NativeViewHost(view, label: "Quick Look", scrolling: .view))
            preview.kind = "native"
        }
        put(self.store.viewer, \.preview, preview)
    }

    /// Opens attachments or media in the viewer (`ChatsModel.chatViewer`, which the SwiftUI viewer shows too).
    package func openViewer(_ urls: [URL], index: Int, titles: [String]) {
        self.app?.chatViewer = ChatViewerItem(urls: urls, index: index, titles: titles)
    }

    // MARK: The clocks

    private func updateTicker() {
        let streaming = self.mirrors.values.contains { $0.doc.isStreaming }
        if streaming, self.ticker == nil {
            self.ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for m in self.mirrors.values where m.doc.isStreaming { m.scheduleMirror() }
                    if !self.mirrors.values.contains(where: { $0.doc.isStreaming }) {
                        self.ticker?.invalidate()
                        self.ticker = nil
                    }
                }
            }
        }
    }

    func streamingChanged() { self.updateTicker() }

    // MARK: Anchors

    /// A named control appeared in a chat: `MGTestAnchors` reads its frame from the tree, while its chat is in front.
    private func register(_ name: String) {
        guard !self.anchorNames.contains(name) else { return }
        self.anchorNames.insert(name)
        let store = self.store
        EditorAnchors.set(name, frame: { [weak self] in
            MainActor.assumeIsolated {
                // The chats on a surface of their own: in a host of their own (`attachView`) or in the window's tree.
                let extras = self.map { $0.extras.keys.map(\.uuidString) } ?? []
                let shown = ["viewer", store.centre.front, store.helper.front].filter { !$0.isEmpty } + extras
                guard let (chat, f) = store.anchor(name, in: shown) else { return nil }
                let view = self?.extraViews[chat]?.view ?? EditorBridge.canvasView
                guard let view, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { [weak self] in
            MainActor.assumeIsolated {
                let extras = self.map { Array($0.extraViews.keys) } ?? []
                let shown = [store.centre.front, store.helper.front].filter { !$0.isEmpty } + extras
                if let (chat, _) = store.anchor(name, in: shown), let view = self?.extraViews[chat]?.view { return view.window }
                return EditorBridge.canvasView?.window
            }
        })
    }

    // MARK: What the surfaces ask

    func mirror(_ chat: String) -> ChatMirror? {
        guard let id = UUID(uuidString: chat) else { return nil }
        return self.mirrors[id]
    }

    @discardableResult package func perform(_ action: ChatAction) -> Bool {
        guard let app else { return false }
        switch action {
        case .invoke(let chat, let name):
            if chat.isEmpty { return self.slotAction(name, app) }
            // The chat's sheets: for whichever chat they show (the Studio agent's too, which no mirror here keeps).
            if name.hasPrefix("sheet/") {
                guard let sheets = ChatSheetsBridge.current, let doc = sheets.doc, doc.id.uuidString == chat else { return false }
                return sheets.invoke(name, doc)
            }
            if chat == "viewer" {
                guard let run = self.viewerActions[name] else { return false }
                run()
                return true
            }
            return self.mirror(chat)?.invoke(name) ?? false
        case .draft(let chat, let text):
            return self.mirror(chat)?.typed(text) ?? false
        case .field(let chat, let name, let text):
            if ["pr.", "memory.", "schedule."].contains(where: name.hasPrefix) { return ChatSheetsBridge.current?.field(name, text) ?? false }
            return self.mirror(chat)?.side?.field(name, text) ?? false
        case .send(let chat):
            guard let m = self.mirror(chat) else { return false }
            return m.send()
        case .stop(let chat):
            guard let m = self.mirror(chat), m.doc.isStreaming else { return false }
            app.chatsModel.stopReply(m.doc)
            return true
        case .answer(let chat, let call, let answers):
            guard let m = self.mirror(chat), m.doc.question?.callID == call else { return false }
            m.doc.answerQuestion(answers.isEmpty ? nil : answers.map { a in
                UserAnswer(picked: a?.choices ?? [], other: a?.text.flatMap { $0.isEmpty ? nil : $0 })
            })
            return true
        case .keepPlanning(let chat, let note):
            guard let m = self.mirror(chat), m.doc.plan != nil else { return false }
            let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
            m.doc.answerPlan(.keepPlanning(n.isEmpty ? nil : n))
            return true
        case .resend(let chat, let turn, let text):
            guard let m = self.mirror(chat), let id = UUID(uuidString: turn), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            m.doc.editingTurnID = nil
            app.chatsModel.resend(m.doc, editing: id, text: text)
            return true
        case .drop(let chat, let urls):
            guard let m = self.mirror(chat) else { return false }
            m.notice = app.chatsModel.attach(urls, to: m.doc)
            m.scheduleMirror()
            return true
        case .viewerStep(let delta):
            guard var item = app.chatViewer else { return false }
            let i = item.index + delta
            guard item.urls.indices.contains(i) else { return false }
            item.index = i
            app.chatViewer = item
            return true
        case .viewerClose:
            guard app.chatViewer != nil else { return false }
            app.chatViewer = nil
            return true
        }
    }

    /// The helper column's buttons.
    private func slotAction(_ name: String, _ app: AppModel) -> Bool {
        switch name {
        case "dock:close": app.closePromptDock()
        case "helper:close": app.showHelper = false
        case "helper:new": app.startNewHelper(app.active)
        default: return false
        }
        return true
    }
}

extension Array {
    /// The element at `i`, or nil past the ends.
    func chatElement(_ i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
