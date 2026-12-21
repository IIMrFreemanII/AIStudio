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

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The transcript's rows of a mirrored chat: a message is several rows (a reply's text, each tool call, its foot), so
/// the transcript builds only what is near the view. A message's first row is named `t:<turn id>`, its others
/// `t:<turn id>#<part>`, stable while a reply streams in.
extension ChatMirror {
    private enum Part { case message, head, text, step, foot }

    func rows(_ chats: ChatsModel) -> [ChatRowItem] {
        let doc = self.doc
        let turns = doc.transcript.turns
        let shown = turns.filter { $0.role != .tool }
        var results: [String: ChatTurn] = [:]
        for t in turns { if let id = t.toolCallID { results[id] = t } }
        let runs = AgentRuns(shown, transcript: doc.transcript)
        let steps: StepLayout? = doc.isAgent ? StepLayout(results: results, asking: doc.permission?.call.id, statusLine: true) : nil
        let live = doc.liveTurnID
        let folder = chats.chatStore.filesFolder(doc.id)
        var out: [ChatRowItem] = []
        out.reserveCapacity(turns.count * 2)
        var started: Set<UUID> = []
        var last: Part?

        func emit(_ t: ChatTurn, _ name: String, _ part: Part, newReply: Bool = false, _ make: (inout ChatRowData) -> Void) {
            let first = started.insert(t.id).inserted
            let id = first ? "t:" + t.id.uuidString : "t:\(t.id.uuidString)#\(name)"
            let gap: Float
            switch (last, part) {
            case (nil, _): gap = 0
            case (.message, _), (_, .message): gap = 18
            case _ where newReply && (steps == nil || t.speaker != nil): gap = 18
            case (.step, .step): gap = 2
            case (.head, _): gap = 4
            case (.text, .text): gap = 10
            case (_, .foot): gap = 8
            case (.step, .text): gap = 12
            default: gap = 8
            }
            var data = ChatRowData()
            data.gap = gap
            data.turn = t.id.uuidString
            data.highlighted = doc.highlightTurnID == t.id && first
            make(&data)
            out.append(self.cell(id, data))
            last = part
        }

        // An open look group: its calls and the replies they came in.
        var groupCalls: [ToolCall] = []
        var groupTurns: [ChatTurn] = []
        func flush() {
            guard let first = groupCalls.first else { return }
            if groupCalls.count == 1 {
                emit(groupTurns[0], "step:\(first.id)", .step) { self.step(&$0, first, results, chats) }
            } else {
                let calls = groupCalls
                emit(groupTurns[0], "looks:\(first.id)", .step) { self.looks(&$0, key: "looks:\(first.id)", calls: calls, results) }
            }
            groupCalls = []
            groupTurns = []
        }

        for t in shown {
            guard t.role == .assistant else {
                flush()
                emit(t, "", .message) { self.message(&$0, t, folder, chats) }
                continue
            }
            let isLive = live == t.id
            let text = doc.isCharacter ? CharacterDisplay.markdown(t, phases: doc.mediaPhase) : t.text
            let foot = t.error != nil || (!isLive && !runs.bare.contains(t.id))
            if let steps, !groupCalls.isEmpty, text.isEmpty, t.error == nil, t.speaker == nil, !t.toolCalls.isEmpty,
               t.toolCalls.allSatisfy(steps.groups) {
                groupCalls += t.toolCalls
                groupTurns.append(t)
                if foot {
                    flush()
                    emit(t, "foot", .foot) { self.foot(&$0, t, run: runs.steps[t.id], latest: runs.latest.contains(t.id), live: isLive, chats) }
                }
                continue
            }
            flush()
            var newReply = true
            let waiting = text.isEmpty && isLive && t.toolCalls.isEmpty && !(steps?.statusLine ?? false)
            if !(t.reasoning ?? "").isEmpty || waiting || t.speaker != nil || !text.isEmpty || (isLive && t.toolCalls.isEmpty) {
                emit(t, "text", .text, newReply: newReply) { self.reply(&$0, t, text: text, live: isLive, waiting: waiting, chats) }
                newReply = false
            }
            for call in t.toolCalls {
                if let steps, steps.groups(call) {
                    if groupCalls.isEmpty { groupTurns.append(t) }
                    groupCalls.append(call)
                } else {
                    flush()
                    emit(t, "step:\(call.id)", .step, newReply: newReply) { self.step(&$0, call, results, chats) }
                }
                newReply = false
            }
            if foot || (newReply && groupCalls.isEmpty) {
                flush()
                emit(t, "foot", .foot, newReply: newReply) { self.foot(&$0, t, run: runs.steps[t.id], latest: runs.latest.contains(t.id), live: isLive, chats) }
            }
        }
        flush()
        // While the agent works: what it's doing, for how long, and its to-do list.
        if doc.isAgent, doc.isStreaming {
            var data = ChatRowData(kind: .status)
            data.gap = 14
            let (activity, onYou) = ChatFacts.activity(doc, shown: shown, results: results)
            data.title = activity + "…"
            data.asking = onYou
            if let started = ChatFacts.runStart(shown) ?? doc.requestStarted {
                data.detail = StepClock.clock(Date().timeIntervalSince(started))
            }
            if let key = doc.modelKey, let note = chats.llm.gpuNotes[key] { data.notice = note }
            let todos = doc.liveTodos ?? (ChatFacts.todoListIsCurrent(doc) ? doc.transcript.todoList : [])
            if !todos.isEmpty {
                let done = todos.filter { $0.status == "completed" }.count
                data.text = done == todos.count ? "All done" : "Tasks"
                data.todos = todos.map { Self.planItem($0) }
            }
            data.anchor = "status-line"
            out.append(self.cell("status", data))
        }
        if let lastShown = shown.last, lastShown.role == .assistant, let items = lastShown.followUps, !items.isEmpty,
           !doc.isStreaming, doc.question == nil {
            var data = ChatRowData(kind: .followUps)
            data.gap = 18
            data.followUps = items
            out.append(self.cell("followUps", data))
        }
        let ids = Set(out.map(\.id))
        if self.cells.count > ids.count { self.cells = self.cells.filter { ids.contains($0.key) } }
        return out
    }

    /// The row's item, kept by id; its data written only when it changed.
    private func cell(_ id: String, _ data: ChatRowData) -> ChatRowItem {
        let item = self.cells[id] ?? ChatRowItem(id: id)
        self.cells[id] = item
        put(item, \.data, data)
        return item
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Messages that aren't replies

    private func message(_ d: inout ChatRowData, _ t: ChatTurn, _ folder: URL, _ chats: ChatsModel) {
        let doc = self.doc
        let key = t.id.uuidString
        if let e = t.flowEvent {
            d.kind = .event
            d.title = "Flow “\(e.name)” \(e.status)"
            d.text = String(e.summary.prefix(1200))
            d.detail = e.status == "done" ? "checkmark.circle" : "xmark.octagon"
            d.failed = e.status != "done"
            return
        }
        if let e = t.sessionEvent {
            d.kind = .event
            let verb = e.status == "failed" ? "failed" : e.status == "stopped" ? "stopped" : "finished"
            d.title = "Session “\(e.title)” \(verb)" + (e.branch.map { " · \($0)" } ?? "")
            d.text = e.report
            d.detail = e.status == "failed" ? "xmark.octagon" : e.status == "stopped" ? "stop.circle" : "checkmark.circle"
            d.failed = e.status == "failed"
            d.buttons = [ChatButtonSpec("Open", action: self.act("open:\(e.childID)") { [weak chats] in chats?.openChat(e.childID) })]
            return
        }
        if t.summary == true {
            d.kind = .summary
            d.text = t.text
            let open = "sum:" + key
            d.expanded = doc.openRuns.contains(open)
            d.toggleAction = self.act("toggle:" + open) { doc.toggleOpen(open) }
            return
        }
        d.kind = .user
        d.title = "You"
        // Attachments
        let images = t.images
        let titles = images.indices.map { j in (ChatTurn.isVideo(images[j]) ? "Video" : "Image") + (images.count > 1 ? " \(j + 1)" : "") }
        let urls = images.map { folder.appendingPathComponent($0) }
        let motion = chats.host.motionCharacter(doc)
        d.attachments = images.enumerated().map { i, name in
            let video = ChatTurn.isVideo(name)
            var a = ChatAttachmentSpec(name: name, path: urls[i].path, thumbnail: video ? ChatsModel.posterURL(urls[i]).path : urls[i].path,
                                       kind: video ? .video : .image, help: video ? "Video (click to play)" : "Image (click to view)",
                                       action: self.act("view:\(key):\(i)") { [weak self] in self?.bridge?.openViewer(urls, index: i, titles: titles) })
            if video, let c = motion {
                a.copyMovesTitle = "Have \(c.name) Do This"
                a.copyMoves = self.act("moves:\(key):\(name)") { [weak chats] in chats?.host.requestMotion(doc, clip: name, character: c) }
            }
            return a
        } + (t.files ?? []).map { f in
            ChatAttachmentSpec(name: f.name, path: "", kind: .file, help: "\(f.name) (click to preview)",
                               action: self.act("file:\(key):\(f.name)") { [weak self] in
                                   guard let url = Self.previewURL(f, folder) else { return }
                                   self?.bridge?.openViewer([url], index: 0, titles: [f.name])
                               })
        }
        if let q = t.quote {
            d.quoteTitle = "Replying to \(q.title ?? q.source ?? (q.role == .user ? "your message" : q.role == .tool ? "a tool result" : "the reply"))"
            d.quoteText = q.text
            d.quoteAction = self.act("quote:\(key)") { [weak chats] in chats?.showQuoted(doc, q) }
        }
        d.editing = doc.editingTurnID == t.id
        // A long message (a paste): its first lines, Show more and Open.
        if let preview = CollapsedText.message(t.text) {
            let open = "msg:" + key
            let isOpen = doc.openRuns.contains(open)
            d.text = isOpen ? String(t.text.prefix(20_000)) : preview.text
            d.extraButtons = [
                ChatButtonSpec(isOpen ? "Show less" : "Show more · \(preview.lines.formatted()) lines", action: self.act("toggle:" + open) { doc.toggleOpen(open) },
                               symbol: isOpen ? "chevron.up" : "chevron.down", style: .borderless, anchor: "message-more:" + key),
                ChatButtonSpec("Open", action: self.act("openText:" + key) { [weak self] in self?.openText(t, folder) },
                               symbol: "arrow.up.left.and.arrow.down.right", help: "Show the whole message in the viewer", style: .borderless,
                               anchor: "message-open:" + key),
            ]
        } else {
            d.text = t.text
        }
        if d.editing { d.text = t.text }
        if !d.editing, !doc.isStreaming {
            d.buttons = [ChatButtonSpec("Reply to This Message", action: self.act("reply:" + key) { [weak chats] in chats?.quote(doc, t.text, from: t) },
                                        symbol: "arrowshape.turn.up.left", help: "Reply to this message", style: .icon),
                         ChatButtonSpec("Edit Message", action: self.act("edit:" + key) { doc.editingTurnID = t.id },
                                        symbol: "pencil", help: "Edit and send again (the old version stays as a branch)", style: .icon)]
            if doc.isCoding {
                d.buttons.append(ChatButtonSpec("Rewind to Here", action: self.act("rewindTo:" + key) { [weak chats] in chats?.prepareRewind(doc, to: t.id) },
                                                symbol: "clock.arrow.circlepath", help: "Rewind files and chat to before this message", style: .icon))
            }
        }
        var menu: [MGMenuItem] = [
            .button("Copy") { [weak self] in self?.copy(t.text) },
            .button("Reply") { [weak chats] in chats?.quote(doc, t.text, from: t) },
            .button("Edit…", enabled: !doc.isStreaming) { doc.editingTurnID = t.id },
        ]
        if doc.isCoding { menu.append(.button("Rewind to Here…", enabled: !doc.isStreaming) { [weak chats] in chats?.prepareRewind(doc, to: t.id) }) }
        menu.append(.button("Fork from Here", enabled: !doc.isStreaming) { [weak chats] in chats?.fork(doc, at: t.id) })
        d.menu = self.entries(menu, "user:" + key)
        self.versions(&d, t)
    }

    private func versions(_ d: inout ChatRowData, _ t: ChatTurn) {
        let doc = self.doc
        let siblings = doc.transcript.siblings(of: t.id)
        guard siblings.count > 1, let i = siblings.firstIndex(where: { $0.id == t.id }) else { return }
        d.versions = "\(i + 1) / \(siblings.count)"
        if i > 0, !doc.isStreaming {
            let prev = siblings[i - 1].id
            d.previousVersion = self.act("version:\(t.id):prev") { doc.transcript.select(prev) }
        }
        if i < siblings.count - 1, !doc.isStreaming {
            let next = siblings[i + 1].id
            d.nextVersion = self.act("version:\(t.id):next") { doc.transcript.select(next) }
        }
    }

    /// The original when it was kept, else the text written out (once) for the preview.
    static func previewURL(_ f: ChatFile, _ folder: URL) -> URL? {
        if let stored = f.stored { return folder.appendingPathComponent(stored) }
        let dir = folder.appendingPathComponent("previews", isDirectory: true)
        let url = dir.appendingPathComponent((f.name as NSString).lastPathComponent)
        if (try? String(contentsOf: url, encoding: .utf8)) != f.text {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard (try? f.text.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        }
        return url
    }

    private func openText(_ t: ChatTurn, _ folder: URL) {
        let url = folder.appendingPathComponent("message-\(t.id.uuidString).txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? t.text.write(to: url, atomically: true, encoding: .utf8)
        }
        self.bridge?.openViewer([url], index: 0, titles: ["Your message"])
    }

    // MARK: A reply

    private func reply(_ d: inout ChatRowData, _ t: ChatTurn, text: String, live: Bool, waiting: Bool, _ chats: ChatsModel) {
        let doc = self.doc
        let key = t.id.uuidString
        d.kind = .reply
        if let who = t.speaker, let c = chats.host.charactersModel.character(who) {
            d.title = c.name
        } else {
            d.title = t.model ?? doc.modelKey.flatMap { chats.llm.model($0)?.name } ?? doc.transcript.modelID ?? "Assistant"
        }
        d.text = text
        if let r = t.reasoning, !r.isEmpty {
            d.thinkingLive = live && text.isEmpty
            d.thinking = d.thinkingLive ? String(r.suffix(1200)) : r
            d.thinkingSummary = t.thinkingSeconds.map { "Thought for \(ChatFacts.thinkingDuration($0))" } ?? "Thoughts"
        }
        if waiting, !doc.isAgent { d.waiting = ChatFacts.waitingLine(doc) }
        d.streaming = live && text.isEmpty && (t.reasoning ?? "").isEmpty && d.waiting.isEmpty && t.toolCalls.isEmpty
        d.runsCode = doc.isCoding
        if d.runsCode { d.closedCodeBlocks = ChatRowData.closedCodeBlocks(in: d.text) }
        if !text.isEmpty {
            d.buttons = [ChatButtonSpec("Copy", action: self.act("copy:" + key) { [weak self] in self?.copy(t.text) }, symbol: "doc.on.doc", help: "Copy", style: .icon),
                         ChatButtonSpec("Reply to This Message", action: self.act("reply:" + key) { [weak chats] in chats?.quote(doc, t.text, from: t) },
                                        symbol: "arrowshape.turn.up.left", help: "Reply to this message", style: .icon)]
        }
        d.menu = self.replyMenu(t, live: live, chats)
    }

    private func replyMenu(_ t: ChatTurn, live: Bool, _ chats: ChatsModel) -> [ChatMenuEntry] {
        let doc = self.doc
        let menu: [MGMenuItem] = [
            .button("Copy") { [weak self] in self?.copy(t.text) },
            .button("Reply") { [weak chats] in chats?.quote(doc, t.text, from: t) },
            .button("Regenerate", enabled: !doc.isStreaming) { [weak chats] in chats?.regenerate(doc, t.id) },
            .button("Fork from Here", enabled: !doc.isStreaming && !live) { [weak chats] in chats?.fork(doc, at: t.id) },
        ]
        return self.entries(menu, "reply:" + t.id.uuidString)
    }

    // MARK: A reply's foot

    private func foot(_ d: inout ChatRowData, _ t: ChatTurn, run: [ChatTurn]?, latest: Bool, live: Bool, _ chats: ChatsModel) {
        let doc = self.doc
        let key = t.id.uuidString
        d.kind = .foot
        d.notice = t.notice ?? ""
        if let e = t.error {
            if e == "Stopped" {
                d.error = e
            } else {
                let summary = ReplyError.summary(e)
                d.error = summary ?? e
                d.errorDetail = summary != nil ? e : ""
                let context = e.lowercased().contains("context length")
                if !live, !doc.isStreaming, doc.transcript.turns.last?.id == t.id {
                    d.errorButtons = [ChatButtonSpec("Try Again", action: self.act("retry:" + key) { [weak chats] in chats?.regenerate(doc, t.id) },
                                                     help: "Send the same request again (this reply stays as a branch)",
                                                     style: context ? .bordered : .prominent, anchor: "try-again")]
                    if context {
                        d.errorButtons.append(ChatButtonSpec("Compact", action: self.act("compact:" + key) { [weak chats] in chats?.compact(doc) },
                                                             help: "Summarize the conversation so far to make room, then send your message again",
                                                             enabled: !doc.compacting))
                    }
                }
            }
        }
        if !live, chats.canAdoptPlan(doc, t) {
            d.adoptPlan = true
            _ = self.act("adopt:acceptEdits") { [weak chats] in chats?.adoptPlan(doc, t.id, mode: .acceptEdits) }
            _ = self.act("adopt:ask") { [weak chats] in chats?.adoptPlan(doc, t.id, mode: .ask) }
        }
        let versions = doc.transcript.siblings(of: t.id).count > 1
        guard !live, t.notice == nil, run != nil || versions else { return }
        self.versions(&d, t)
        if let run, !doc.isStreaming {
            let text = run.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            d.buttons = [ChatButtonSpec("Regenerate", action: self.act("regenerate:" + key) { [weak chats] in chats?.regenerate(doc, t.id) },
                                        symbol: "arrow.clockwise", help: "Another reply (this one stays as a branch)", style: .icon),
                         ChatButtonSpec("Copy", action: self.act("copyRun:" + key) { [weak self] in self?.copy(text) },
                                        symbol: "doc.on.doc", help: run.count > 1 ? "Copy the replies' text" : "Copy", style: .icon)]
            if !text.isEmpty {
                d.buttons.append(ChatButtonSpec("Reply to This Message", action: self.act("replyRun:" + key) { [weak chats] in chats?.quote(doc, text, from: t) },
                                                symbol: "arrowshape.turn.up.left",
                                                help: "Reply to this message (or select a passage, then right-click › Reply with Selection)", style: .icon))
            }
        }
        if let run {
            let (text, help) = ChatFacts.runStats(run, effort: t.effort)
            d.stats = text
            d.statsHelp = help
        }
        d.latest = latest
    }

    // MARK: A look group

    private func looks(_ d: inout ChatRowData, key: String, calls: [ToolCall], _ results: [String: ChatTurn]) {
        let doc = self.doc
        d.kind = .looks
        d.title = StepSummary.lookGroup(names: calls.map(\.name))
        d.status = calls.contains { doc.toolStatus(results[$0.id]) == "running" } ? "running" : "done"
        d.expanded = doc.transcript.showAllSteps == true || doc.openRuns.contains(key)
        d.toggleAction = self.act("toggle:" + key) { doc.toggleOpen(key) }
        d.lines = calls.map { results[$0.id]?.toolTitle ?? StepSummary.activity(name: $0.name, arguments: $0.arguments) }
        d.anchor = "look-group:" + key
    }

    // MARK: A tool call

    private func step(_ d: inout ChatRowData, _ call: ToolCall, _ results: [String: ChatTurn], _ chats: ChatsModel) {
        let doc = self.doc
        let result = results[call.id]
        let status = doc.toolStatus(result)
        let asking = doc.permission?.call.id == call.id
        let args = try? ToolArgs(json: call.arguments)
        func arg(_ k: String) -> String? { args?.string(k).flatMap { $0.isEmpty ? nil : $0 } }
        d.kind = .step
        d.turn = call.id
        d.name = call.name
        d.title = result?.toolTitle ?? StepSummary.activity(name: call.name, arguments: call.arguments)
        d.status = asking ? "waiting" : status
        let isDiff = ["edit_file", "multi_edit", "write_file"].contains(call.name)
        let isCommand = call.name == "run_command"
        let isTask = call.name == "task"
        let isGraphEdit = call.name == "edit_graph" || call.name == "set_prompt"
        let expanded = doc.toolOpen[call.id] ?? (doc.transcript.showAllSteps == true || asking || (isGraphEdit && status == "done"))
        d.expanded = expanded
        let id = call.id
        d.toggleAction = self.act("tool:" + id) { doc.toolOpen[id] = !expanded }
        switch call.name {
        case "ask_user":
            let questions = (try? UserQuestion.parse(ToolArgs(json: call.arguments))) ?? []
            d.asking = doc.question?.callID == call.id
            d.questions = questions.map { q in
                ChatQuestionSpec(header: q.header ?? "", question: q.question, multiSelect: q.multiSelect,
                                 options: q.options.map { ChoiceOption($0.label, description: $0.description) })
            }
            switch status {
            case "running": d.title = questions.first?.question ?? "Asking…"
            case "done":
                let detail = result?.toolDetail ?? ""
                d.title = detail == "Skipped" ? "Skipped: \(questions.first?.question ?? "")" : detail.replacingOccurrences(of: "\n", with: " · ")
            default: d.title = result?.text ?? "Not answered"
            }
            return
        case "exit_plan":
            d.plan = arg("plan") ?? ""
            d.asking = doc.plan?.callID == call.id
            d.planStatus = status == "running" ? "Waiting…" : result?.toolDetail ?? result?.text ?? "Not answered"
            if doc.isCoding { d.planOpen = self.act("plan:open:" + id) { [weak chats] in chats?.showPlan(doc, id) } }
            d.anchor = "plan-row:" + id
            return
        case "show_widget":
            d.kind = .widget
            d.title = arg("title") ?? "Widget"
            let page = WidgetFacts.args(call)
            // Its HTML still streaming in: "Building the widget…".
            let building = page == nil || (result == nil && doc.isStreaming && call.arguments.last != "}")
            d.failed = result?.toolStatus == "failed"
            d.text = d.failed ? result?.text ?? "" : ""
            d.status = building && !d.failed ? "running" : "done"
            d.anchor = "widget:" + call.id
            if let page, !building, !d.failed {
                let callID = call.id
                d.buttons = [
                    ChatButtonSpec("Expand", action: self.act("widget:expand:" + callID) { [weak chats] in
                        guard let chats else { return }
                        WidgetHosts.shared.expand(doc, callID, title: page.title, html: page.html, chats: chats)
                    }, symbol: "arrow.up.left.and.arrow.down.right", help: "Open in its own window", style: .icon),
                    ChatButtonSpec("Reload", action: self.act("widget:reload:" + callID) { WidgetHosts.shared.reload(callID) },
                                   symbol: "arrow.clockwise", help: "Reload", style: .icon),
                    ChatButtonSpec("Copy HTML", action: self.act("widget:copy:" + callID) { WidgetFacts.copy(page.html) },
                                   symbol: "doc.on.doc", help: "Copy the HTML", style: .icon),
                    ChatButtonSpec("Save", action: self.act("widget:save:" + callID) { WidgetFacts.save(title: page.title, html: page.html) },
                                   symbol: "square.and.arrow.down", help: "Save as a web page", style: .icon),
                ]
            }
            return
        case "propose_session", "flow":
            let card = call.name == "flow" ? ChatFacts.flowCard(chats, doc, call, result) : ChatFacts.proposalCard(chats, doc, call, result)
            guard let card else { break }
            d.kind = .event
            d.title = card.title
            d.detail = card.symbol
            d.text = card.text
            d.failed = card.failed
            d.buttons = card.buttons.enumerated().map { i, b in
                ChatButtonSpec(b.title, action: self.act("card:\(id):\(i)", b.action), style: b.prominent ? .prominent : .bordered)
            }
            return
        case "todo_write":
            let todos = TodoWriteTool.list(json: call.arguments)
            let done = todos.filter { $0.status == "completed" }.count
            _ = done
            d.title = "Updated tasks"
            d.todos = todos.map { Self.planItem($0) }
            return
        default:
            break
        }
        if isDiff, let detail = result?.toolDetail {
            let (a, r) = Self.diffCounts(detail)
            d.added = a
            d.removed = r
        }
        if let review = doc.reviews[call.id] {
            d.review = (review.allowed ? "Auto mode's reviewer allowed this" : "Auto mode's reviewer blocked this") + (review.reason.isEmpty ? "." : ": " + review.reason)
            d.reviewAllowed = review.allowed
        }
        // The step's buttons: the page, the file, a memory change's Undo.
        if call.name == "open_page", doc.isCoding, let url = self.pageURL(call, result, arg("url")) {
            d.buttons.append(ChatButtonSpec("Show Page", action: self.act("page:" + id) { [weak chats] in chats?.openWebPage(doc, url) },
                                            symbol: "globe", help: "Show the page in the side panel", style: .icon))
        }
        if ["memory_write", "memory_delete"].contains(call.name), status == "done", let store = chats.memoryStore(for: doc), let name = arg("name") {
            d.buttons.append(ChatButtonSpec("Undo", action: self.act("memoryUndo:" + id) { _ = try? store.undo(MemoryStore.sanitize(name)) },
                                            help: "Take this memory change back"))
        }
        if doc.isCoding, ["read_file", "edit_file", "multi_edit", "write_file"].contains(call.name), let path = arg("path"),
           chats.relativeProjectPath(doc, path) != nil {
            let line = call.name == "read_file" ? args?.int("offset") : nil
            d.buttons.append(ChatButtonSpec("Show File", action: self.act("file:" + id) { [weak chats] in chats?.showProjectFile(doc, path: path, line: line) },
                                            symbol: "eye", help: "Show the file in the side panel", style: .icon))
        }
        // The Studio agent's steps: Put Back (a free change), Show Where (back to where it happened).
        if doc.isStudio, let app = self.app {
            let facts = app.studio.step(call.id)
            if facts.reverted { d.title += " (put back)" }
            if facts.waitingOnUser, status == "running" { d.status = "waiting" }
            if facts.canRevert, !doc.isStreaming {
                d.buttons.append(ChatButtonSpec("Put Back", action: "studio:revert:" + id, symbol: "arrow.uturn.backward",
                                                help: "Put back what was there before this change", style: .icon, anchor: "studio-revert:" + id))
            }
            if facts.canRevisit {
                d.buttons.append(ChatButtonSpec("Show Where", action: "studio:revisit:" + id, symbol: "scope",
                                                help: "Show where this happened", style: .icon, anchor: "studio-revisit:" + id))
            }
        }
        // What a closed step shows under its line.
        let resultLine: String? = result.flatMap { r in
            status == "running" ? nil : StepSummary.result(name: call.name, arguments: call.arguments, status: status, text: r.text, detail: r.toolDetail)
        }
        d.failed = status == "failed"
        if isTask {
            let source = status == "running" ? (doc.toolOutputs[call.id] ?? "") : (result?.toolDetail ?? "")
            let steps = source.split(separator: "\n").filter { $0.hasPrefix("•") }.map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }
            if status == "running" {
                d.lines = steps.isEmpty ? ["Thinking…"] : Array(steps.suffix(3))
                if steps.count > 3 { d.moreTitle = "+\(steps.count - 3) more \(steps.count - 3 == 1 ? "step" : "steps")" }
            } else if let resultLine {
                d.resultLine = resultLine
            }
        } else if isCommand, !asking {
            let running = status == "running"
            let text = running ? (doc.toolOutputs[call.id] ?? "") : (result?.text ?? "")
            let output = !running && text.hasPrefix("exit status ") ? text.firstIndex(of: "\n").map { String(text[text.index(after: $0)...]) } ?? "" : text
            let tail = StepSummary.tail(output, lines: 4)
            d.resultLine = resultLine ?? ""
            d.lines = tail.lines
            d.linesMono = true
            if tail.hidden > 0, !expanded { d.moreTitle = "+\(tail.hidden) \(tail.hidden == 1 ? "line" : "lines")" }
        } else if isDiff, status == "done", let detail = result?.toolDetail, !detail.isEmpty {
            d.diff = Self.diffLines(detail, limit: expanded ? 5000 : 400)
            d.diffTitle = arg("path").map { ($0 as NSString).lastPathComponent } ?? "Diff"
        } else if let resultLine {
            d.resultLine = resultLine
        }
        // Its pictures, recordings and 3D models.
        let folder = chats.chatStore.filesFolder(doc.id)
        let images = result?.images ?? []
        let isDraft = call.name == "draft"
        let label = isDraft ? (result?.text.split(separator: ":").first.map(String.init).flatMap { $0.hasPrefix("Try ") ? $0 : nil } ?? "Draft") : "Screenshot"
        let imageURLs = images.map { folder.appendingPathComponent($0) }
        let imageTitles = images.indices.map { label + (images.count > 1 ? " \(isDraft ? "frame " : "")\($0 + 1)" : "") }
        d.attachments = images.enumerated().map { i, name in
            ChatAttachmentSpec(name: name, path: imageURLs[i].path, kind: .image, help: "\(label) (click to view)",
                               action: self.act("toolImage:\(id):\(i)") { [weak self] in self?.bridge?.openViewer(imageURLs, index: i, titles: imageTitles) })
        }
        let files = result?.toolFiles ?? []
        for name in files {
            let ext = (name as NSString).pathExtension.lowercased()
            let url = folder.appendingPathComponent(name)
            let model3D = ext == "glb" || ext == "usdz"
            let title = model3D ? "3D model" : name.localizedCaseInsensitiveContains("turntable") ? "Turntable" : isDraft ? label : "Recording"
            // A 3D model's card shows its poster (rendered once, off main, beside the file).
            let thumbnail = model3D ? Viewer3DBridge.posterPath(url) { [weak self] in self?.scheduleMirror() } : ChatsModel.posterURL(url).path
            d.attachments.append(ChatAttachmentSpec(name: name, path: url.path, thumbnail: thumbnail,
                                                    kind: model3D ? .model3D : .video, help: "\(title) (click to play)",
                                                    action: self.act("toolFile:\(id):\(name)") { [weak self] in self?.bridge?.openViewer([url], index: 0, titles: [title]) }))
        }
        // Opened: what it was given and what it returned.
        if expanded {
            if isCommand {
                let live = doc.toolOutputs[call.id]
                d.arguments = "$ " + (result?.toolDetail ?? arg("command") ?? "")
                d.result = String((status == "running" ? (live ?? "") : (result?.text ?? "")).suffix(20_000))
            } else if isTask {
                d.arguments = String((arg("prompt") ?? "").prefix(600))
                d.result = String((status == "running" ? (doc.toolOutputs[call.id] ?? "") : (result?.text ?? "")).suffix(20_000))
            } else if call.name == "flow", status == "running" {
                d.arguments = arg("script") ?? arg("name").map { "The saved flow “\($0)”" } ?? ""
            } else {
                d.arguments = String(call.arguments.prefix(4000))
                d.result = String((result?.text ?? "").prefix(4000))
            }
        }
        // Waiting on the user: what it asks.
        if asking, let request = doc.permission {
            d.asking = true
            d.permissionQuestion = ChatFacts.permissionQuestion(request)
            if !request.inProject { d.permissionNotes.append(ChatNotice("This is outside the project folder.")) }
            if let risk = request.risk { d.permissionNotes.append(ChatNotice(risk)) }
            if let note = request.reviewNote { d.permissionNotes.append(ChatNotice(note, symbol: "checkmark.shield", tone: .secondary)) }
            d.permissionAlways = ChatFacts.permissionAlways(request) ?? ""
        }
    }

    /// The page an `open_page` call showed (what it loaded, else its address; a project path as a file).
    private func pageURL(_ call: ToolCall, _ result: ChatTurn?, _ arg: String?) -> URL? {
        if let d = result?.toolDetail, let u = URL(string: d), u.scheme != nil { return u }
        guard let s = arg?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.contains("://") { return URL(string: s) }
        if s.lowercased().hasPrefix("localhost:") || s.hasPrefix("127.0.0.1:") { return URL(string: "http://" + s) }
        return self.doc.projectURL.map { s.hasPrefix("/") ? URL(fileURLWithPath: s) : $0.appendingPathComponent(s) }
    }

    /// Lines added and removed in a unified diff.
    static func diffCounts(_ diff: String) -> (Int, Int) {
        var a = 0, r = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { a += 1 }
            if line.hasPrefix("-"), !line.hasPrefix("---") { r += 1 }
        }
        return (a, r)
    }

    /// A unified diff as the library's `DiffLine`s, numbered from its hunks' headers; at most `limit` lines.
    static func diffLines(_ diff: String, limit: Int) -> [DiffLine] {
        var out: [DiffLine] = []
        var old = 0, new = 0
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            guard out.count < limit else { break }
            let line = String(raw)
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") { continue }
            if line.hasPrefix("@@") {
                // @@ -a,b +c,d @@
                let parts = line.split(separator: " ")
                if parts.count >= 3 {
                    old = Int(parts[1].dropFirst().split(separator: ",").first ?? "") ?? old
                    new = Int(parts[2].dropFirst().split(separator: ",").first ?? "") ?? new
                }
                out.append(DiffLine(kind: .hunk, text: line))
            } else if line.hasPrefix("+") {
                out.append(DiffLine(kind: .added, text: String(line.dropFirst()), newLine: new))
                new += 1
            } else if line.hasPrefix("-") {
                out.append(DiffLine(kind: .removed, text: String(line.dropFirst()), oldLine: old))
                old += 1
            } else if !line.isEmpty || !out.isEmpty {
                out.append(DiffLine(kind: .context, text: line.hasPrefix(" ") ? String(line.dropFirst()) : line, oldLine: old, newLine: new))
                old += 1
                new += 1
            }
        }
        while out.last?.kind == .context, out.last?.text.isEmpty == true { out.removeLast() }
        return out
    }
}
