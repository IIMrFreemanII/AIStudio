import AIStudioLibrary
import Agent
import AppKit
import Characters
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGDesign
import MGSurfaces
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// One chat on a MetalGraphics surface: what it shows, written into its `ChatSurfaceChat` on main, and what its
/// buttons and menus do. While a reply streams the mirror runs once per main-queue turn and writes only the rows that
/// changed: each row's data is compared, and a reply's text reaches only its row's `MarkdownText`.
@MainActor
final class ChatMirror {
    let doc: ChatDocument
    let chat: ChatSurfaceChat
    weak var app: AppModel?
    weak var bridge: ChatBridge?
    let compact: Bool
    private var pending = false
    private var detached = false
    var cells: [String: ChatRowItem] = [:]
    /// What each named button and menu item does; kept as rows come and go (a row reused unchanged keeps its names).
    var actions: [String: @MainActor () -> Void] = [:]
    /// The draft as the tree last reported it; a draft main changed (a suggestion, ↑) goes back with a new revision.
    var reported: String?
    var draftRevision = 0
    var focusRevision = 0
    var mcpDismissed = false
    private var wasStreaming = false
    private var lastLeaf: UUID?
    private var lastWaiting: String?
    private var lastHighlight: UUID?
    /// A note from the last attach (too big, not a text file…).
    var notice: String?
    /// The quotes posted by text views and code blocks ("Reply with Selection", ⌘L), as SwiftUI's chat takes them.
    private var quoting: NSObjectProtocol?
    private var prWatch: Task<Void, Never>?

    init(doc: ChatDocument, app: AppModel, bridge: ChatBridge, compact: Bool) {
        self.doc = doc
        self.app = app
        self.bridge = bridge
        self.compact = compact
        self.chat = bridge.store.chat(doc.id.uuidString)
        self.reported = doc.draft
        self.attachHosts()
        // On screen (or kept built behind the one in front), as SwiftUI's chat counts itself: "Reply with Selection"
        // and a file's "Reply to Lines" are offered.
        ChatQuoting.visibleChats += 1
        self.quoting = NotificationCenter.default.addObserver(forName: ChatQuoting.notification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.quote(note.object as? String) }
        }
        if let chats = app.chatsModel as ChatsModel? {
            Task { await chats.llm.refreshAll() }
            chats.refreshGitSoon(doc)
            chats.refreshCodeGraph(doc)
            chats.refreshProjectFiles(doc)
        }
    }

    func detach() {
        guard !self.detached else { return }
        self.detached = true
        ChatQuoting.visibleChats -= 1
        if let quoting { NotificationCenter.default.removeObserver(quoting) }
        self.quoting = nil
        self.prWatch?.cancel()
        self.prWatch = nil
    }

    /// In front of the Centre: the repository looked at again, the host told (as SwiftUI's chat did on coming forward).
    func cameToFront() {
        guard let chats = self.chats else { return }
        chats.refreshGitSoon(self.doc)
        chats.refreshCodeGraph(self.doc)
        chats.refreshProjectFiles(self.doc)
        chats.host.chatShown(self.doc)
    }

    /// The app is active again: files edited elsewhere are read again.
    func appBecameActive(front: Bool) {
        guard let chats = self.chats else { return }
        chats.refreshGitSoon(self.doc)
        chats.refreshCodeGraph(self.doc)
        chats.refreshProjectFiles(self.doc)
        chats.checkOpenFiles(self.doc)
        self.doc.filesRevision += 1
        if front { chats.host.chatShown(self.doc) }
    }

    /// While a pull request's checks run, its state is read again every 30 seconds.
    private func watchPullRequest() {
        let pending = (self.doc.git?.pr?.pending ?? 0) > 0
        guard pending != (self.prWatch != nil) else { return }
        self.prWatch?.cancel()
        self.prWatch = nil
        guard pending else { return }
        self.prWatch = Task { @MainActor [weak self] in
            while let self, !self.detached, (self.doc.git?.pr?.pending ?? 0) > 0 {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { break }
                await self.chats?.refreshGit(self.doc)
            }
        }
    }

    /// A posted passage: the chat holding it takes it, else the one in front (not a kept one behind it).
    private func quote(_ text: String?) {
        guard let text, !self.detached, let app, let chats = self.chats, let bridge else { return }
        let id = self.doc.id.uuidString
        guard self.compact || bridge.store.centre.front == id else { return }
        let holds = self.doc.transcript.turns.contains { $0.text.contains(text) || ($0.toolDetail ?? "").contains(text) }
        if holds || (app.activeChat === self.doc && !self.compact) { chats.quoteSelection(self.doc, text) }
    }

    private var chats: ChatsModel? { self.app?.chatsModel }

    func scheduleMirror() {
        guard !self.pending, !self.detached else { return }
        self.pending = true
        DispatchQueue.main.async {
            self.pending = false
            self.mirror()
        }
    }

    // MARK: The mirror

    func mirror() {
        guard !self.detached, let chats else { return }
        let state = withObservationTracking { () -> (ChatHeaderData, ChatBannerData, ChatEmptyData, ChatComposerData, [ChatRowItem], Bool) in
            let rows = self.rows(chats)
            // The app's parts (a prompt chat's bar and cost card, the widgets' hosts), and what they read.
            self.fillParts(chats)
            _ = (self.doc.costGate, self.doc.uiAccessNeeded, self.doc.editorExpanded, self.doc.sidePanel, self.doc.git?.pr?.pending)
            return (self.header(chats), self.banners(chats), self.empty(chats), self.composer(chats), rows, self.doc.isStreaming)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        let m = self.chat.model
        put(m, \.title, self.doc.title)
        put(m, \.kind, self.kind)
        put(m, \.header, state.0)
        put(m, \.banners, state.1)
        put(m, \.empty, state.2)
        put(m, \.composer, state.3)
        let side = self.doc.isCoding && !self.compact && !(self.app?.chatViewer != nil || self.app?.viewerResult != nil)
        put(m, \.sideShown, side)
        put(m, \.sideWidth, self.sideWidth)
        put(m, \.editorExpanded, self.doc.isCoding && self.doc.editorExpanded && self.doc.openFiles.list.active != nil)
        // The Studio agent's chat: its plan, prompt card and gate bar are the agent's parts (MGStudios' Studio panel).
        let studio = self.doc.isStudio
        put(m, \.hasBar, self.doc.isPrompt || studio)
        put(m, \.barPart, studio ? "studio-bar" : "bar")
        put(m, \.hasGate, self.doc.costGate != nil || studio)
        put(m, \.gatePart, studio && self.doc.costGate == nil ? "studio-gate" : "gate")
        self.watchPullRequest()
        self.chat.setRows(state.4)
        self.followScrolls()
        if state.5 != self.wasStreaming {
            self.wasStreaming = state.5
            self.bridge?.streamingChanged()
        }
    }

    private var kind: String {
        if self.doc.isCoding { return "coding" }
        if self.doc.isGraphHelper { return "helper" }
        if self.doc.isPrompt { return "prompt" }
        if self.doc.isCharacter { return "character" }
        if self.doc.isStudio { return "studio" }
        if self.doc.isObject3D { return "object" }
        return "chat"
    }

    private var sideWidth: Float {
        let rail: Float = 41
        guard let pane = self.doc.sidePanel else { return rail }
        let json = AppDefaults.shared.string(forKey: "sidePanelWidths") ?? ""
        return Float(SidePanelWidths.width(json, pane)) + rail + 1
    }

    /// A new message or branch goes to the bottom; a highlighted turn (a quote's original) to the middle; a card
    /// waiting on the user into view.
    private func followScrolls() {
        var request = self.chat.model.request
        let leaf = self.doc.transcript.activeLeaf
        if leaf != self.lastLeaf {
            let first = self.lastLeaf == nil
            self.lastLeaf = leaf
            if !first {
                request.row = "bottom"
                request.revision += 1
            }
        }
        if let h = self.doc.highlightTurnID, h != self.lastHighlight {
            request.row = "t:" + h.uuidString
            request.anchor = "center"
            request.highlight = h.uuidString
            request.revision += 1
        }
        self.lastHighlight = self.doc.highlightTurnID
        let waiting = self.doc.waitingCallID
        if waiting != self.lastWaiting {
            self.lastWaiting = waiting
            if let waiting, let row = self.chat.rowIDs.first(where: { $0.hasSuffix("#step:" + waiting) || $0.hasSuffix(":" + waiting) }) {
                request.row = row
                request.anchor = "bottom"
                request.revision += 1
            }
        }
        put(self.chat.model, \.request, request)
    }

    /// Scrolls the transcript to a row (find, chat.scroll): "bottom", "top", or a row's id.
    func scroll(to row: String, anchor: String = "center") {
        var request = self.chat.model.request
        request.row = row
        request.anchor = anchor
        request.revision += 1
        put(self.chat.model, \.request, request)
    }

    // MARK: Actions

    /// Names an action; the same name keeps its latest body.
    func act(_ name: String, _ body: @escaping @MainActor () -> Void) -> String {
        self.actions[name] = body
        return name
    }

    /// `MGMenuItem`s as the surface's menu entries, their actions named by where they sit.
    func entries(_ items: [MGMenuItem], _ prefix: String) -> [ChatMenuEntry] {
        items.enumerated().map { i, item -> ChatMenuEntry in
            let name = "\(prefix)/\(i):\(item.title)"
            switch item.kind {
            case .separator: return .separator
            case .header: return .header(item.title)
            case .submenu(let children):
                return ChatMenuEntry(kind: .submenu, title: item.title, enabled: item.enabled, children: self.entries(children, name))
            case .action(let run):
                return ChatMenuEntry(kind: .item, title: item.title, checked: item.checked, enabled: item.enabled,
                                     destructive: item.destructive, action: self.act(name, run))
            }
        }
    }

    func invoke(_ name: String) -> Bool {
        guard let chats, let app else { return false }
        let doc = self.doc
        if let run = self.actions[name] {
            run()
            self.scheduleMirror()
            return true
        }
        switch name {
        case "attach":
            guard !ServerConnection.isAutomatedRun else { return false }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.message = "Images, videos, or text and code files up to 256 KB"
            guard panel.runModal() == .OK else { return false }
            doc.attachNote = nil
            self.notice = chats.attach(panel.urls, to: doc)
        case "dictate":
            guard !ServerConnection.isAutomatedRun else { return false }
            ChatFacts.toggleDictation(doc)
        case "compact":
            guard !doc.isStreaming, !doc.compacting else { return false }
            chats.compact(doc)
        case "mode:cycle":
            guard doc.isAgent else { return false }
            doc.mode = doc.mode.cycled(auto: doc.isCoding)
        case "recall":
            guard doc.draft.isEmpty, let last = ChatFacts.lastMessage(doc) else { return false }
            self.setDraft(last)
        case "todos:toggle": doc.todosCollapsed.toggle()
        case "mcp:trust":
            guard let root = doc.projectURL else { return false }
            chats.mcpTrust.trust(root)
        case "mcp:dismiss": self.mcpDismissed = true
        case "quote:show":
            guard let q = doc.replyTo else { return false }
            chats.showQuoted(doc, q)
        case "quote:remove": doc.replyTo = nil
        case "queued:edit": chats.unqueue(doc)
        case "queued:remove": doc.queued = nil
        case "edit:cancel": doc.editingTurnID = nil
        case "permission:allow", "permission:always", "permission:deny":
            guard doc.permission != nil else { return false }
            doc.answer(name == "permission:allow" ? .allow : name == "permission:always" ? .allowAlways : .deny)
        case "plan:acceptEdits", "plan:ask":
            guard doc.plan != nil else { return false }
            doc.answerPlan(.approve(name == "plan:acceptEdits" ? .acceptEdits : .ask))
        default:
            if name.hasPrefix("suggest:"), let i = Int(name.dropFirst(8)), let s = self.emptySuggestions.chatElement(i) {
                self.setDraft(s)
            } else if name.hasPrefix("followUp:"), let i = Int(name.dropFirst(9)),
                      let items = doc.transcript.turns.last(where: { $0.role == .assistant })?.followUps, let s = items.chatElement(i) {
                chats.sendText(doc, s)
            } else if name.hasPrefix("link:"), let url = URL(string: String(name.dropFirst(5))) {
                if !chats.openChatLink(url, in: doc), !ServerConnection.isAutomatedRun { NSWorkspace.shared.open(url) }
            } else if name.hasPrefix("studio:") {
                // The Studio panel's buttons and its steps' Put Back and Show Where: the agent does them.
                guard doc.isStudio, app.studio.perform(String(name.dropFirst(7))) else { return false }
            } else if name.hasPrefix("run:") {
                guard doc.isCoding else { return false }
                chats.runInTerminal(doc, String(name.dropFirst(4)))
            } else {
                _ = app
                return false
            }
        }
        self.scheduleMirror()
        return true
    }

    /// The tree's text: the draft as typed.
    func typed(_ text: String) -> Bool {
        self.reported = text
        if self.doc.draft != text { self.doc.draft = text }
        if self.doc.isCoding, self.doc.fileIndex == nil, ComposerSuggestions.mentionQuery(text) != nil {
            self.chats?.refreshProjectFiles(self.doc)
        }
        return true
    }

    /// Main changes the draft: the field takes it.
    func setDraft(_ text: String) {
        self.doc.draft = text
        self.scheduleMirror()
    }

    func send() -> Bool {
        guard let chats else { return false }
        let doc = self.doc
        guard !doc.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !doc.pending.isEmpty, doc.preparingVideos == 0 else { return false }
        chats.send(doc)
        self.scheduleMirror()
        return true
    }

    func focus() {
        self.focusRevision += 1
        self.scheduleMirror()
    }

    // MARK: Hosts: the side panel, the expanded editor

    private func attachHosts() {
        guard self.doc.isCoding, let app else { return }
        let doc = self.doc
        if self.chat.host("side") == nil, let make = ChatBridge.makeSide {
            self.chat.setHost("side", NativeViewHost(label: "Side panel", scrolling: .view) { MainActor.assumeIsolated { make(app, doc) } })
        }
        if self.chat.host("editor") == nil, let make = ChatBridge.makeEditor {
            self.chat.setHost("editor", NativeViewHost(label: "Editor", scrolling: .view) { MainActor.assumeIsolated { make(app, doc) } })
        }
    }
}
