import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGDesign
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The header, the banners, the empty state and the composer of a mirrored chat.
extension ChatMirror {
    // MARK: Header

    func header(_ chats: ChatsModel) -> ChatHeaderData {
        let doc = self.doc
        var h = ChatHeaderData()
        let key = doc.modelKey
        let m = key.flatMap { chats.llm.model($0) }
        h.modelTitle = m?.name ?? doc.transcript.modelID ?? "Choose a model"
        h.modelMenu = self.entries(ChatFacts.modelMenu(chats, doc), "model")
        if let text = ChatFacts.engineText(chats, doc) {
            let state = ChatFacts.engineStatus(chats, doc, key!)?.state ?? "cold"
            h.engine = text.label(state)
            h.engineState = state
            h.modelHelp = "The model this chat talks to. " + text.help(state)
        } else if key?.isClaude == true {
            h.engine = "Subscription"
            h.engineState = "ready"
        }
        var items = ChatFacts.codingHeader(chats, doc) + chats.host.featureHeaderEntries(doc) + ChatFacts.promptHeader(chats, doc)
        if self.compact { items.removeAll { $0.id == "more" } }
        h.items = items.map { e in
            ChatHeaderItem(id: e.id, title: e.title, symbol: e.symbol, help: e.help, menu: self.entries(e.menu, "header:" + e.id),
                           action: e.action.map { self.act("header:" + e.id, $0) } ?? "", anchor: e.anchor)
        }
        if doc.transcript.costUSD > 0 {
            h.cost = String(format: "$%.2f", doc.transcript.costUSD)
            h.costHelp = String(format: "This chat: $%.3f of GPU time for its replies. ", doc.transcript.costUSD)
                + "The model menu shows the GPU's whole warm period, for every chat."
        }
        return h
    }

    // MARK: Banners

    func banners(_ chats: ChatsModel) -> ChatBannerData {
        let doc = self.doc
        var b = ChatBannerData()
        if doc.isAgent && doc.mode == .bypass {
            b.bypass = doc.isGraphHelper ? "Bypass Permissions: the helper edits and runs the workflow without asking."
                : "Bypass Permissions: the agent edits files and runs commands in \(doc.projectURL?.lastPathComponent ?? "the project") without asking."
        }
        if doc.isGraphHelper, !doc.isStreaming, let edit = doc.lastHelperEdit, let wf = chats.host.helperWorkflowInfo(doc), wf.graph == edit.after {
            b.undo = edit.changes.count == 1 ? "1 change to \(wf.name)" : "\(edit.changes.count) changes to \(wf.name)"
            b.undoHelp = edit.changes.joined(separator: "\n")
            b.undoAction = self.act("helper:undo") { [weak chats] in chats?.host.undoHelperEdit(doc) }
        }
        return b
    }

    // MARK: Empty state

    var emptySuggestions: [String] {
        if self.doc.isGraphHelper {
            return ["Explain what this workflow does", "Why doesn't it run?", "Add an upscale before Save",
                    "Write a better prompt, run it and check the result"]
        }
        if self.doc.isStudio {
            return ["Open my latest movie and tell me what's left to do", "Look at the keyframes and retake any that are wrong",
                    "Make an image of a lighthouse at dawn on the cloud GPU"]
        }
        if self.doc.isPrompt {
            return ["A red fox in a snowy forest at dawn, whole body in frame", "A lighthouse keeper on a stormy night, cinematic",
                    "A cozy reading nook with rain on the window, then animate it"]
        }
        return []
    }

    func empty(_ chats: ChatsModel) -> ChatEmptyData {
        let doc = self.doc
        var e = ChatEmptyData()
        e.shown = doc.transcript.turns.isEmpty && !(doc.isCoding && doc.editorExpanded && doc.openFiles.list.active != nil)
        guard e.shown else { return e }
        if chats.llm.servers.isEmpty {
            e.symbol = "server.rack"
            e.title = "No GPU server"
            e.message = "Chats run models on your GPU server (Modal, or a GPU box). Add one in Servers."
            e.button = ChatButtonSpec("Open Servers", action: self.act("empty:servers") { [weak chats] in chats?.host.showServersPanel = true })
        } else if chats.llm.models.isEmpty {
            e.symbol = "link"
            e.title = "No models yet"
            e.message = "Add any model from Hugging Face by its link: it's downloaded to your GPU server, which picks the GPUs it needs."
            e.button = ChatButtonSpec("Add a Model from a Link…", action: self.act("empty:add") { [weak chats] in chats?.llmAddRequest = LLMAddRequest() },
                                      style: .prominent)
        } else if doc.isGraphHelper {
            e.symbol = "wand.and.sparkles"
            e.title = "Graph Helper"
            e.message = "It reads this workflow, changes it (one undo step per reply), runs it and looks at the results."
            e.suggestions = self.emptySuggestions
        } else if doc.isStudio {
            e.symbol = "sparkles"
            e.title = "I can use AIStudio for you"
            e.message = "Make a movie from an idea, write prompts, make images, video and sound, look at the results and fix what's wrong. You'll see where I'm working in the window; any click or key there pauses me. Paid runs wait for you to press Run on the cost sheet."
            e.suggestions = self.emptySuggestions
        } else if doc.isPrompt {
            e.symbol = "wand.and.stars"
            e.title = "Prompt Chat"
            e.message = "Describe a picture or a clip. The engine writes the prompt the way the model reads it, drafts it (each draft shows its cost first), looks at it and fixes what's wrong. Then ask for changes."
            e.suggestions = self.emptySuggestions
        } else {
            e.title = doc.modelKey.flatMap { chats.llm.model($0)?.name } ?? doc.transcript.modelID ?? "New Chat"
            e.message = doc.modelKey?.isClaude == true
                ? "Ask anything. Claude runs on your Claude plan: nothing to start, and no cost per reply."
                : "Ask anything. The GPU starts with your first message and stops a few minutes after the last one."
        }
        return e
    }

    // MARK: Composer

    func composer(_ chats: ChatsModel) -> ChatComposerData {
        let doc = self.doc
        var c = ChatComposerData()
        // The draft: the field's own text comes back as it is; a change from main goes to the field.
        if doc.draft != self.reported {
            self.draftRevision += 1
            self.reported = doc.draft
        }
        c.draft = doc.draft
        c.draftRevision = self.draftRevision
        c.focusRevision = self.focusRevision + doc.composerFocusRequest
        c.placeholder = ChatFacts.placeholder(doc)
        let typed = !doc.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        c.running = doc.isStreaming && !(doc.question != nil && typed)
        c.queues = doc.isStreaming && typed
        c.canSend = (typed || !doc.pending.isEmpty) && doc.preparingVideos == 0
        c.sendHelp = c.queues ? "Queue: sent when this reply ends (↩)" : "Send (↩)"
        c.cardWaits = doc.permission != nil || doc.question != nil || doc.plan != nil || doc.rewindTarget != nil
        c.cyclesMode = doc.isAgent
        // Attachments
        let folder = chats.chatStore.filesFolder(doc.id)
        c.attachments = doc.pending.map { p -> ChatAttachmentSpec in
            switch p {
            case .image(let name):
                let url = folder.appendingPathComponent(name)
                let video = ChatTurn.isVideo(name)
                return ChatAttachmentSpec(name: name, path: url.path, thumbnail: video ? ChatsModel.posterURL(url).path : url.path,
                                          kind: video ? .video : .image, help: video ? "Video (click to play)" : "Image (click to view)",
                                          action: self.act("pending:view:" + name) { [weak self] in self?.bridge?.openViewer([url], index: 0, titles: [name]) },
                                          remove: self.act("pending:remove:" + name) { doc.pending.removeAll { $0.name == name } })
            case .file(let f):
                return ChatAttachmentSpec(name: f.name, path: "", kind: .file, help: "\(f.name)",
                                          remove: self.act("pending:remove:" + f.name) { doc.pending.removeAll { $0.name == f.name } })
            }
        }
        if doc.preparingVideos > 0 {
            c.preparing = doc.preparingVideos == 1 ? "Preparing the video…" : "Preparing \(doc.preparingVideos) videos…"
        }
        // Notices
        let images = doc.pending.contains { if case .image = $0 { return true }; return false }
        let blind = images && doc.modelKey.flatMap { chats.llm.model($0) }.map { $0.vision != true } == true
        if let note = blind ? "This model can't see images or videos: they're left out of what it gets."
            : (self.notice ?? doc.attachNote ?? ChatFacts.dictationProblem(doc)) {
            c.notices.append(ChatNotice(note))
        }
        if doc.modelKey?.isClaude == true, let problem = chats.llm.claudeCLIProblem { c.notices.append(ChatNotice(problem)) }
        if doc.modelKey?.isClaude == true, let limit = chats.llm.claudeLimit?.notice() {
            c.notices.append(ChatNotice(limit, symbol: "gauge.with.dots.needle.67percent",
                                        help: "From your Claude plan's usage, as Claude Code reported it with the last reply"))
        }
        // To-dos (while the agent works they are under the status line)
        if doc.isAgent, !doc.isStreaming, !doc.todos.isEmpty,
           doc.todos.contains(where: { $0.status != "completed" }) || ChatFacts.todoListIsCurrent(doc) {
            let todos = doc.todos
            let done = todos.filter { $0.status == "completed" }.count
            c.todosTitle = (done == todos.count ? "All done" : "Tasks") + (doc.todosCollapsed ? " \(done)/\(todos.count)" : "")
            c.todos = todos.map { Self.planItem($0) }
            c.todosCollapsed = doc.todosCollapsed
        }
        // Rewind
        if let target = doc.rewindTarget {
            let text = doc.transcript.turn(target)?.text.replacingOccurrences(of: "\n", with: " ") ?? ""
            let message = text.count > 60 ? String(text.prefix(60)) + "…" : text
            var card = ChatCardSpec(title: "Rewind to before “\(message)”?", note: "Changes made by commands aren't undone.")
            if let files = doc.rewindFiles {
                if files.isEmpty { card.lines = ["No file changes to undo."] } else {
                    card.lines = ["These files go back as they were:"]
                    let root = doc.projectURL?.standardizedFileURL.path
                    card.mono = files.prefix(12).map { f in root.map { f.path.hasPrefix($0 + "/") ? String(f.path.dropFirst($0.count + 1)) : f.path } ?? f.path }
                    if files.count > 12 { card.lines.append("and \(files.count - 12) more") }
                }
            } else {
                card.lines = ["Loading…"]
            }
            card.buttons = [
                ChatButtonSpec("Rewind Files and Chat", action: self.act("rewind:both") { [weak chats] in chats?.rewind(doc, files: true, chat: true) }, style: .prominent),
                ChatButtonSpec("Chat Only", action: self.act("rewind:chat") { [weak chats] in chats?.rewind(doc, files: false, chat: true) }),
                ChatButtonSpec("Files Only", action: self.act("rewind:files") { [weak chats] in chats?.rewind(doc, files: true, chat: false) },
                               enabled: !(doc.rewindFiles?.isEmpty ?? true)),
                ChatButtonSpec("Cancel", action: self.act("rewind:cancel") { doc.rewindTarget = nil; doc.rewindFiles = nil }),
            ]
            c.card = card
        } else if let card = self.uiAccessCard() {
            c.card = card
        }
        // The character's media waiting for an OK
        c.bar = chats.host.featureBarEntries(doc).map { e in
            ChatBarRow(id: e.id, text: e.text, buttons: e.buttons.enumerated().map { i, b in
                ChatButtonSpec(b.title, action: self.act("bar:\(e.id):\(i)", b.action), help: b.help, style: b.prominent ? .prominent : .bordered)
            })
        }
        // MCP trust
        if doc.isCoding, !self.mcpDismissed, doc.projectURL != nil {
            let waiting = chats.mcpServers(for: doc).untrusted
            if !waiting.isEmpty { c.trust = "This project's .mcp.json wants to start MCP servers: \(waiting.map(\.name).joined(separator: ", "))." }
        }
        if let q = doc.replyTo {
            c.quoteTitle = "Replying to \(q.title ?? q.source ?? (q.role == .user ? "your message" : q.role == .tool ? "a tool result" : "the reply"))"
            c.quoteText = q.text
        }
        if let q = doc.queued {
            c.queued = q
            c.queuedTitle = doc.isAgent ? "Queued · the agent reads it at its next step" : "Queued · sends when this reply ends"
        }
        c.suggestions = ChatFacts.suggestions(chats, doc).map {
            ChatSuggestionSpec(label: $0.label, detail: $0.detail, draft: $0.draft, file: $0.file ?? "")
        }
        // The bar under the field
        if doc.isAgent && !doc.isStudio && !doc.isPrompt {
            c.modeTitle = doc.mode.title
            c.modeSymbol = ChatFacts.modeSymbol(doc.mode)
            c.modeTone = ChatFacts.modeTone(doc.mode)
            c.modeHelp = ChatFacts.modeHelp(doc)
            c.modeMenu = self.entries(ChatFacts.modeMenu(doc), "mode")
        }
        if let levels = ChatFacts.effortLevels(chats, doc) {
            let cur = doc.transcript.reasoningEffort
            c.effortTitle = cur == nil ? "Default" : ChatFacts.effortLabel(cur)
            c.effortHelp = ChatFacts.effortHelp
            c.effortMenu = self.entries(ChatFacts.effortMenu(levels, doc: doc), "effort")
        }
        if let key = doc.modelKey, let limit = chats.contextLimit(for: key), !doc.transcript.turns.isEmpty {
            let use = doc.transcript.contextUse(overhead: doc.contextOverhead, breakdown: true)
            let share = Double(use.tokens) / Double(limit)
            c.contextShare = Float(share)
            c.contextText = (use.exact ? "" : "~") + "\(Int((share * 100).rounded()))%"
            c.contextHelp = "Context: \(use.exact ? "" : "about ")\(ChatFacts.tokens(use.tokens)) of \(ChatFacts.tokens(limit)) tokens. Click for details."
            c.contextDetail = "\(use.exact ? "" : "~")\(ChatFacts.tokens(use.tokens)) of \(ChatFacts.tokens(limit)) tokens"
            c.contextNote = use.exact ? "Counted by the server for the last reply." : "~ Estimated until the next reply."
            c.contextCompactAt = Float(AgentConfig.defaultCompactAt)
            if let b = use.breakdown {
                let parts: [(String, Int, ThemeHue)] = [("System and tools", b.system, .teal), ("Messages", b.messages, .blue),
                                                        ("Tool calls and results", b.tools, .purple), ("Images and video", b.media, .pink)]
                let scale = Double(max(limit, use.tokens))
                c.contextParts = parts.filter { $0.1 > 0 }.map { ChatContextPart(name: $0.0, tokens: ChatFacts.tokens($0.1), share: Float(Double($0.1) / scale), hue: $0.2) }
            }
            c.showsCompact = share >= 0.6
            c.compacting = doc.compacting
            c.canCompact = !doc.isStreaming && !doc.compacting
        }
        if let (hint, help) = ChatFacts.coldHint(chats, doc) {
            c.coldHint = hint
            c.coldHelp = help
        }
        c.canDictate = !self.compact
        c.dictating = ChatFacts.dictating(doc)
        return c
    }

    static func planItem(_ t: ToolContext.Todo) -> PlanItem {
        let status: PlanItemStatus = t.status == "completed" ? .completed : t.status == "in_progress" ? .inProgress : .pending
        return PlanItem(t.status == "in_progress" ? (t.activeForm ?? t.content) : t.content, status: status)
    }
}
