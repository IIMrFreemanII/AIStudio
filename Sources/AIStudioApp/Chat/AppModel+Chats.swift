import Agent
import AppKit
import Foundation
import PDFKit
import ImageIO
import LLMClient
import UIControl

/// Chat tabs: opening, closing, sending, and saving them.
extension AppModel {
    package var chatStore: ChatStore { ChatStore(root: library.chats) }

    package func reloadChats() { chatSummaries = chatStore.list() }

    /// A new chat with the given model (else the last one used, else the first installed one), in front.
    @discardableResult
    package func newChat(model key: LLMKey? = nil) -> ChatDocument {
        let k = key ?? defaultChatModel
        let doc = ChatDocument(transcript: ChatTranscript(serverID: k?.serverID, modelID: k?.modelID))
        chats.append(doc)
        activeChatID = doc.id
        return doc
    }

    /// A chat with this model, in front: the newest empty plain chat already using it, else a new one (a click on a
    /// model in Servers › Language Models).
    func chat(with key: LLMKey) {
        if let doc = chats.last(where: { $0.modelKey == key && $0.transcript.turns.isEmpty && $0.transcript.projectPath == nil }) {
            openChat(doc.id)
        } else {
            newChat(model: key)
        }
    }

    /// A coding chat in a project folder: the agent's tools work there, with the permission mode chosen in the chat.
    @discardableResult
    package func newCodingChat(project: URL, model key: LLMKey? = nil) -> ChatDocument {
        let doc = newChat(model: key)
        doc.transcript.projectPath = project.standardizedFileURL.path
        doc.transcript.title = project.lastPathComponent
        doc.mode = .ask
        return doc
    }

    /// Asks for a project folder, then opens a coding chat in it.
    func chooseProjectAndChat() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open in Chat"
        panel.message = "The coding agent reads, edits and runs commands in this folder (asking first, by default)."
        let box = NSButton(checkboxWithTitle: "Work in a new git worktree", target: nil, action: nil)
        box.state = (UserDefaults.standard.object(forKey: "newChatWorktree") as? Bool ?? true) ? .on : .off
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 36))
        box.frame = NSRect(x: 10, y: 6, width: 280, height: 24)
        holder.addSubview(box)
        panel.accessoryView = holder
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let wanted = box.state == .on
        if persistSettings { UserDefaults.standard.set(wanted, forKey: "newChatWorktree") }
        startCodingSession(in: url, worktree: wanted)
    }

    /// A new coding session in `url`, in a git worktree of its own when `worktree` (default: the choice last made in
    /// the folder panel).
    func startCodingSession(in url: URL, worktree: Bool? = nil) {
        let wanted = worktree ?? (UserDefaults.standard.object(forKey: "newChatWorktree") as? Bool ?? true)
        guard wanted, !Self.isAutomatedRun || worktree == true else { newCodingChat(project: url); return }
        Task { @MainActor in
            guard let repo = await GitWorktree.repoRoot(url) else { newCodingChat(project: url); return }
            let f = DateFormatter()
            f.dateFormat = "yyMMdd-HHmm"
            let base = await GitWorktree.currentBranch(repo)
            do {
                let made = try await GitWorktree.create(repo: repo, branch: worktreeBranchPrefix + "session-" + f.string(from: Date()),
                                                        base: base)
                let doc = newCodingChat(project: made.path)
                doc.transcript.title = url.lastPathComponent
                doc.transcript.worktree = SessionWorktree(repo: repo.path, path: made.path.path, branch: made.branch,
                                                          base: base ?? "HEAD")
                refreshGitSoon(doc)
            } catch {
                let doc = newCodingChat(project: url)
                doc.attachNote = "Couldn't make a worktree: \(error.localizedDescription)"
            }
        }
    }

    /// Opens a saved chat (or brings it to the front if it's loaded).
    package func openChat(_ id: UUID) {
        // The Studio agent's sessions open in its floating panel.
        if studio.chat?.id == id || chatSummaries.first(where: { $0.id == id })?.studio == true {
            studio.open(chatID: id)
            return
        }
        if let doc = chats.first(where: { $0.id == id }) {
            doc.isRecent = true
            activeChatID = id
            return
        }
        // A 3D object's agent chat opens with its object.
        if let object = objects.first(where: { $0.chat?.id == id })?.id
            ?? (chatSummaries.first(where: { $0.id == id })?.object3D == true ? chatStore.load(id)?.object3D : nil) {
            objects3D.openObject3D(object)
            return
        }
        // The docked prompt chat shows beside its workflow.
        if let dock = promptDock, dock.id == id, let wf = dock.workflowID {
            activate(wf)
            activeChatID = nil
            return
        }
        // A tab's graph helper opens docked on that tab.
        if let wf = tabs.first(where: { $0.helperChatID == id }) {
            activate(wf.id)
            activeChatID = nil
            showHelper = true
            return
        }
        guard var t = chatStore.load(id) else { reloadChats(); return }
        t.stopRunningTools()
        chats.append(ChatDocument(transcript: t))
        activeChatID = id
    }

    package func activateChat(_ id: UUID) {
        guard let doc = chats.first(where: { $0.id == id }) else { return }
        doc.isRecent = true
        activeChatID = id
    }

    /// ⌘W on a chat: it leaves the recent list and the front (what was used before it comes back). A working session
    /// goes on in the background, nothing stops; anything else is saved and unloaded.
    package func closeChat(_ id: UUID) {
        guard let doc = chats.first(where: { $0.id == id }) else { return }
        doc.isRecent = false
        leaveFront(.chat(id))
        flushOpenFiles(doc)
        saveChat(doc)
        if !doc.isBusy {
            closeOpenFiles(doc)
            doc.task?.cancel()
            doc.jobs.stopAll()
            closeTerminals(doc)
            chats.removeAll { $0 === doc }
        }
    }

    /// Saves and unloads a hidden session that has nothing left going on.
    func unloadIfHidden(_ doc: ChatDocument) {
        guard !doc.isRecent, !doc.isBusy, !doc.compacting, doc.task == nil, activeChatID != doc.id,
              doc.terminals.isEmpty else { return }  // a shell running in a terminal keeps its chat
        closeOpenFiles(doc)
        saveChat(doc)
        chats.removeAll { $0 === doc }
    }

    package func deleteChat(_ id: UUID) {
        if let doc = chats.first(where: { $0.id == id }) {
            stopReply(doc)
            doc.jobs.stopAll()
            closeTerminals(doc)
            doc.isRecent = false
            leaveFront(.chat(id))
            chats.removeAll { $0.id == id }
        }
        chatStore.delete(id, useTrash: !Self.isAutomatedRun)
        reloadChats()
    }

    /// Saves a chat that has something in it.
    package func saveChat(_ doc: ChatDocument) {
        guard !doc.transcript.turns.isEmpty else { return }
        try? chatStore.save(doc.transcript)
        reloadChats()
    }

    package var lastChatModel: LLMKey? {
        get {
            guard let d = UserDefaults.standard.data(forKey: "lastChatModel") else { return nil }
            return try? JSONDecoder().decode(LLMKey.self, from: d)
        }
        set {
            guard persistSettings else { return }
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "lastChatModel")
        }
    }

    package func setModel(_ key: LLMKey, for doc: ChatDocument) {
        doc.transcript.serverID = key.serverID
        doc.transcript.modelID = key.modelID
        lastChatModel = key
    }

    // MARK: sending

    /// Sends the draft as a user message and streams the reply.
    package func send(_ doc: ChatDocument) {
        // Dictation's later words would otherwise fill the emptied composer again.
        if ChatDictation.shared.isOn(doc) { ChatDictation.shared.stop() }
        flushOpenFiles(doc)
        let text = doc.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A question card is open: what's typed answers it ("Other" for each question), and the reply goes on.
        if let q = doc.question {
            guard !text.isEmpty else { return }
            doc.draft = ""
            doc.answerQuestion(q.questions.map { _ in UserAnswer(other: text) })
            return
        }
        if text == "/compact", !doc.transcript.turns.isEmpty {
            doc.draft = ""
            compact(doc)
            return
        }
        // A reply is running: the message waits for it (several are joined), see `sendQueued`.
        if doc.isStreaming, !text.isEmpty {
            doc.queued = [doc.queued, text].compactMap { $0 }.joined(separator: "\n\n")
            doc.draft = ""
            return
        }
        guard !text.isEmpty || !doc.pending.isEmpty, !doc.isStreaming, !doc.compacting, doc.preparingVideos == 0 else { return }
        doc.draft = ""
        if doc.transcript.turns.isEmpty, !doc.isCharacter {
            doc.transcript.title = ChatTranscript.title(from: text.isEmpty ? doc.pending.first?.name ?? "" : text)
        }
        let files = doc.pending.compactMap { if case .file(let f) = $0 { return f }; return nil }
        var turn = ChatTurn(role: .user, text: text, images: doc.pending.compactMap {
            if case .image(let name) = $0 { return name }; return nil
        }, files: files.isEmpty ? nil : files)
        turn.quote = doc.replyTo
        turn.context = widgetContext(doc)
        // A coding chat's `/skill args`: the typed text stays, the model also gets the skill's instructions.
        if let root = doc.projectURL, let expansion = SkillStore.expand(text, skills: loadSkills(root: root)) {
            turn.context = [turn.context, expansion].compactMap { $0 }.joined(separator: "\n\n")
        }
        doc.transcript.append(turn)
        doc.pending = []
        doc.replyTo = nil
        doc.autoContinues = 0
        reply(doc)
    }

    /// Sends `text` as the user's message (a follow-up chip, a widget's `sendPrompt`), unless a reply is running.
    package func sendText(_ doc: ChatDocument, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !doc.isStreaming, doc.question == nil else { return }
        let draft = doc.draft
        doc.draft = t
        send(doc)
        doc.draft = draft  // what was being written stays
    }

    /// After a reply: the message queued meanwhile goes out if the reply ended well. After Stop or an error it goes
    /// back into the composer instead, so nothing is sent that the user may no longer mean. True when it was sent.
    @discardableResult
    func sendQueued(_ doc: ChatDocument) -> Bool {
        guard let q = doc.queued, !doc.isStreaming else { return false }
        doc.queued = nil
        if doc.transcript.turns.last?.error != nil || doc.compacting {
            unqueue(doc, q)
            return false
        }
        sendText(doc, q)
        return doc.isStreaming
    }

    /// Puts queued text back in the composer, before what's being written.
    func unqueue(_ doc: ChatDocument, _ text: String? = nil) {
        guard let q = text ?? doc.queued else { return }
        doc.queued = nil
        doc.draft = doc.draft.isEmpty ? q : q + "\n\n" + doc.draft
    }

    /// Starts a reply to a passage: the quote bar above the composer.
    package func quote(_ doc: ChatDocument, _ text: String, from turn: ChatTurn?, source: String? = nil) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        doc.replyTo = ChatQuote(turnID: turn?.id, role: turn?.role ?? (source != nil ? .tool : .assistant), text: t, source: source)
    }

    /// A reply to a selection: the source is the newest shown message (or tool result) that contains it.
    func quoteSelection(_ doc: ChatDocument, _ text: String) {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = doc.transcript.turns.last { $0.text.contains(needle) || ($0.toolDetail ?? "").contains(needle) }
        quote(doc, needle, from: source)
    }

    /// Shows the turn a quote came from: its branch, scrolled to and flashed.
    func showQuoted(_ doc: ChatDocument, _ quote: ChatQuote) {
        // A file's lines: the file in the Files tab with them selected.
        if let path = quote.path, let start = quote.startLine {
            showProjectFile(doc, path: path, line: start)
            fileBuffer(doc, path)?.reveal(lines: start...max(start, quote.endLine ?? start))
            return
        }
        guard let id = quote.turnID, doc.transcript.turn(id) != nil else { return }
        if !doc.transcript.turns.contains(where: { $0.id == id }) { doc.transcript.select(id) }
        // A tool result is shown on the card of the assistant turn that made the call.
        var target = id
        if let t = doc.transcript.turn(id), t.role == .tool, let call = t.toolCallID,
           let owner = doc.transcript.turns.last(where: { $0.toolCalls.contains { $0.id == call } }) {
            target = owner.id
        }
        doc.highlightTurnID = target
        Task { @MainActor [weak doc] in
            try? await Task.sleep(for: .seconds(1.2))
            if doc?.highlightTurnID == target { doc?.highlightTurnID = nil }
        }
    }

    /// Widgets whose state changed since the last message, for the model (hidden in the user's message).
    func widgetContext(_ doc: ChatDocument) -> String? {
        let changed = doc.widgetStates.filter { doc.sentWidgetStates[$0.key] != $0.value }
        guard !changed.isEmpty else { return nil }
        doc.sentWidgetStates.merge(changed) { _, new in new }
        let calls = doc.transcript.turns.flatMap(\.toolCalls)
        let lines = changed.sorted { $0.key < $1.key }.map { id, state -> String in
            let title = calls.last { $0.id == id && $0.name == "show_widget" }
                .flatMap { try? ToolArgs(json: $0.arguments).string("title") } ?? "widget"
            return "[Widget \"\(title)\" state: \(state)]"
        }
        return lines.joined(separator: "\n")
    }

    /// Sends an edited version of a user message: a new branch from the same point, then a reply.
    package func resend(_ doc: ChatDocument, editing id: UUID, text: String) {
        guard !doc.isStreaming, let old = doc.transcript.turn(id), old.role == .user else { return }
        var turn = ChatTurn(role: .user, text: text, images: old.images, files: old.files)
        turn.date = Date()
        doc.transcript.branch(from: id, with: turn)
        reply(doc)
    }

    /// Another reply in place of `id` (kept as a sibling), from the same messages before it.
    package func regenerate(_ doc: ChatDocument, _ id: UUID) {
        guard !doc.isStreaming, let old = doc.transcript.turn(id), old.role == .assistant else { return }
        // Send only up to the message it answers (that message's newest branch may go on past it).
        doc.transcript.activeLeaf = old.parent
        reply(doc, nextTo: id)
    }

    /// Streams an assistant reply after the shown branch (or next to `sibling`, a retry).
    func reply(_ doc: ChatDocument, nextTo sibling: UUID? = nil) {
        func add(_ t: ChatTurn) {
            if let sibling { doc.transcript.branch(from: sibling, with: t) } else { doc.transcript.append(t) }
        }
        guard let key = doc.modelKey, let client = llm.client(key.serverID) else {
            var t = ChatTurn(role: .assistant, text: "")
            t.error = llm.servers.isEmpty ? "Add a GPU server in Servers first." : "Choose a model for this chat."
            add(t)
            return
        }
        lastChatModel = key
        if doc.isCharacter {
            // A retry is the same character's reply again; a new message goes to whoever answers it.
            let again = sibling.flatMap { doc.transcript.turn($0)?.speaker }.map { [$0] }
            characterReply(doc, key: key, client: client, add: add, speakers: again)
            return
        }
        if let root = doc.projectURL {
            let skills = loadSkills(root: root)
            let inline = llm.model(key)?.reasoningParser == nil
            let codeGraph = codeGraphEnabled
            let graphTools: [any AgentTool] = codeGraph ? [CodeGraphTool()] : []
            let task = TaskTool(client: client.chat, model: key.modelID, tools: TaskTool.defaultTools + graphTools + [WebFetchTool()],
                                reasoningEffort: doc.transcript.reasoningEffort, inlineThinking: inline)
            var tools: [any AgentTool] = CodingTools.all + graphTools + [WebFetchTool(), OpenPageTool(), ExitPlanTool(), task, FlowTool()]
                + SessionTools.all + [ReadTerminalTool()] + UITools.all
            tools.append(WebSearchTool(apiKey: searchAPIKey))  // DuckDuckGo without a key
            if !skills.isEmpty { tools.append(UseSkillTool(skills: skills)) }
            let coAuthor = gitCoAuthorLine(for: doc)
            var setup = AgentSetup(tools: tools, root: root) {
                let map = codeGraph ? await ProjectGraphs.shared.hubs(root: root) : nil
                let base = await ProjectContext.systemPrompt(root: root, mode: doc.mode, coAuthor: coAuthor, projectMap: map,
                                                                flows: FlowStore.promptSection(FlowStore.list(root: root)), uiTools: true)
                let section = SkillStore.promptSection(skills)
                return section.isEmpty ? base : base + "\n\n" + section
            }
            setup.readRoots = skills.map(\.folder)
            setup.coding = true
            setup.uiTools = true
            runAgent(doc, key: key, client: client, setup: setup, add: add)
            return
        }
        if doc.isStudio {
            studio.reply(doc, key: key, client: client, add: add)
            return
        }
        if doc.isObject3D {
            object3DReply(doc, key: key, client: client, add: add)
            return
        }
        if doc.isPrompt {
            promptReply(doc, key: key, client: client, add: add)
            return
        }
        if doc.isGraphHelper {
            guard let workflow = document(id: doc.workflowID) ?? (doc.workflowID == nil ? active : nil) else {
                var t = ChatTurn(role: .assistant, text: "")
                t.error = "Its workflow tab was closed."
                add(t)
                return
            }
            let session = GraphHelperSession(app: self, workflow: workflow)
            let mode = doc.mode
            var setup = AgentSetup(tools: GraphHelper.tools(session), root: library.root) {
                GraphHelper.systemPrompt(session, mode: mode)
            }
            setup.finished = { [weak doc] in
                if let edit = session.commit() { doc?.lastHelperEdit = edit }
            }
            runAgent(doc, key: key, client: client, setup: setup, add: add)
            return
        }
        // A plain chat: the chat tools (questions, widgets) when the model calls tools, in the project-less library.
        let root = library.root
        runAgent(doc, key: key, client: client, setup: AgentSetup(tools: [], root: root) { "" }, add: add)
    }

    // MARK: attachments

    /// Adds files to the message being written: images (resized to at most 1536 px, saved with the chat as JPEG),
    /// videos (made smaller in the background, see `saveVideo`) and text files up to 256 KB. Returns why any were left
    /// out.
    @discardableResult
    package func attach(_ urls: [URL], to doc: ChatDocument) -> String? {
        var skipped: [String] = []
        let folder = chatStore.filesFolder(doc.id)
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if Self.videoExtensions.contains(ext) {
                doc.preparingVideos += 1
                Task { @MainActor [weak doc] in
                    let result = await Self.saveVideo(url, into: folder)
                    guard let doc else { return }
                    doc.preparingVideos -= 1
                    switch result {
                    case .success(let name): doc.pending.append(.image(name))
                    case .failure(let e): doc.attachNote = "Couldn't attach \(url.lastPathComponent): \(e.localizedDescription)"
                    }
                }
            } else if ["png", "jpg", "jpeg", "heic", "webp", "gif", "tiff", "bmp"].contains(ext) {
                guard let name = Self.saveImage(url, into: folder) else { skipped.append(url.lastPathComponent); continue }
                doc.pending.append(.image(name))
            } else if let data = try? Data(contentsOf: url), data.count <= 256 * 1024, !data.contains(0),
                      let text = String(data: data, encoding: .utf8) {
                doc.pending.append(.file(ChatFile(name: url.lastPathComponent, text: text)))
            } else if let file = Self.saveOriginal(url, into: folder) {
                doc.pending.append(.file(file))
            } else {
                skipped.append(url.lastPathComponent)
            }
        }
        return skipped.isEmpty ? nil
            : "Left out \(skipped.joined(separator: ", ")): files up to 50 MB can be attached (text files up to 256 KB)."
    }

    /// A file kept as it is (a PDF, a document, an archive, a large text file), up to 50 MB: copied into the chat's
    /// folder for previews. The model gets a PDF's text (up to 256 KB), else a line naming the file.
    static func saveOriginal(_ url: URL, into folder: URL) -> ChatFile? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 50 << 20,
              (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = url.pathExtension.lowercased()
        let name = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
        guard (try? FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name))) != nil else { return nil }
        var text = ""
        if ext == "pdf", let pdf = PDFDocument(url: url), let s = pdf.string {
            let limit = 256 * 1024
            text = s.utf8.count > limit ? String(decoding: s.utf8.prefix(limit), as: UTF8.self)
                + "\n\n[The PDF's text was cut off here: it is longer than 256 KB.]" : s
        }
        return ChatFile(name: url.lastPathComponent, text: text, stored: name, size: size)
    }

    static func saveImage(_ url: URL, into folder: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1536,
                  kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".jpg"
        guard let dest = CGImageDestinationCreateWithURL(folder.appendingPathComponent(name) as CFURL,
                                                         "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? name : nil
    }

    /// The URL each attachment of the sent branch goes to the model as: images as data URLs, videos uploaded to the GPU
    /// server first (once: uploads are content-addressed) as `upload:<name>`. A model without vision gets neither.
    func mediaURLs(_ transcript: ChatTranscript, doc: ChatDocument, vision: Bool,
                   client: LLMServerClient) async throws -> [String: String] {
        guard vision else { return [:] }
        let folder = chatStore.filesFolder(doc.id)
        var out: [String: String] = [:]
        // Tool screenshots older than the last two aren't sent again (`ChatTranscript.messages`): don't read them.
        let shots = transcript.turns.filter { $0.role == .tool && !$0.images.isEmpty }
        let unsent = Set(shots.dropLast(2).flatMap(\.images))
        for name in transcript.attachments where out[name] == nil && !unsent.contains(name) {
            let file = folder.appendingPathComponent(name)
            if ChatTurn.isVideo(name) {
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                doc.engine = EngineStatus(state: "starting", phase: "Uploading video")
                out[name] = try await client.uploadMedia(file) { [weak doc] sent, total, _ in
                    let p = total > 0 ? Double(sent) / Double(total) : nil
                    Task { @MainActor in doc?.engine = EngineStatus(state: "starting", phase: "Uploading video", progress: p) }
                }
                doc.engine = nil
            } else {
                out[name] = Self.imageDataURL(file)
            }
        }
        return out
    }

    static func imageDataURL(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    package func stopReply(_ doc: ChatDocument) {
        // Stopped while the model was still starting for this reply (waiting for a GPU, or loading): cancel the
        // start too, unless another chat is waiting on the same model. Otherwise the GPU starts anyway and runs,
        // billed, until it goes idle.
        if doc.isStreaming, let key = doc.modelKey,
           !chats.contains(where: { $0.id != doc.id && $0.isStreaming && $0.modelKey == key }) {
            let streamSaysStarting = doc.engine.map { $0.state == "starting" || $0.state == "loading" } ?? false
            let unknown = doc.engine == nil  // no status line yet (the first comes after a few seconds), or generating
            if streamSaysStarting || unknown {
                Task {
                    if !streamSaysStarting {  // ask the server: only a model still starting is stopped
                        await llm.refreshStatus(key)
                        guard llm.status(key)?.isStarting == true else { return }
                    }
                    await llm.stop(key)
                }
            }
        }
        doc.task?.cancel()
        doc.costGate = nil  // a prompt chat's draft waiting on its cost card: declined
        if doc.permission != nil { doc.answer(.deny) }
        if doc.question != nil { doc.answerQuestion(nil) }
        if doc.plan != nil { doc.answerPlan(.keepPlanning(nil)) }
    }

    // MARK: the coding agent

    /// Runs the agent for a coding chat or a graph helper: each model message becomes an assistant turn, each tool call
    /// a tool turn (its card), questions go to the chat's permission card.
    package func runAgent(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, setup: AgentSetup,
                  add: @escaping (ChatTurn) -> Void) {
        let vision = llm.model(key)?.vision == true
        let sent = doc.transcript  // the branch as it is now, before the reply's turns
        // Models without a tool parser can't take tools (vLLM refuses them): no chat tools, nothing said about them.
        let callsTools = llm.model(key)?.toolParser != nil
        let plain = setup.tools.isEmpty
        var config = AgentConfig(model: key.modelID, tools: setup.tools + (callsTools && !setup.character ? ChatTools.all : []),
                                 mode: doc.mode, rules: doc.rules)
        config.reasoningEffort = doc.transcript.reasoningEffort
        if setup.character {
            config.temperature = setup.temperature
            config.topP = setup.topP
            config.summarySystem = setup.summarySystem
        }
        config.inlineThinking = llm.model(key)?.reasoningParser == nil
        config.vision = vision
        let limit = contextLimit(for: key)
        config.contextLimit = limit
        // Auto mode's reviewer: the chat's model with thinking off (when it can be switched off), coding chats only.
        if setup.coding, doc.mode == .auto {
            let efforts = llm.model(key)?.efforts ?? []
            let rules = UserDefaults.standard.string(forKey: "autoModeRules")
            config.reviewer = AutoReviewer(client: client.chat, model: key.modelID,
                                           reasoningEffort: efforts.contains("off") ? "off" : nil, extraRules: rules)
        }
        // The tool definitions sent with every request, for the context meter's estimate.
        let toolTokens = ((try? JSONEncoder().encode(config.tools.map(\.spec)))?.count ?? 0) / 4
        let ctx = ToolContext(root: setup.root)
        ctx.readRoots = setup.readRoots
        // Videos a tool sends the model (a recording, a clip draft) go up first; llama.cpp models can't watch them.
        if vision, llm.model(key)?.engine != "llamacpp" {
            ctx.uploadVideo = { url in try await client.uploadMedia(url) }
        }
        if setup.uiTools {
            if doc.uiDriver == nil { doc.uiDriver = UIDriver(filesFolder: chatStore.filesFolder(doc.id)) }
            ctx.ui = doc.uiDriver
        }
        if setup.coding {
            ctx.checkpoints = checkpoints(for: doc)
            ctx.turnID = sent.turns.last { $0.role == .user && $0.summary != true }?.id
            ctx.jobs = doc.jobs
            ctx.sessions = AppSessionHost(model: self, parent: doc.id, depth: doc.transcript.depth ?? 0)
            ctx.flows = AppFlowHost(model: self, chatID: doc.id)
            ctx.flowLimits = flowLimits(for: doc)
            if !doc.jobsObserved {
                doc.jobsObserved = true
                doc.jobs.onChange = { [weak self, weak doc] in
                    Task { @MainActor in
                        guard let doc else { return }
                        doc.runningJobs = doc.jobs.running.map(\.id)
                        if doc.runningJobs.isEmpty, !doc.isStreaming { self?.unloadIfHidden(doc) }
                    }
                }
            }
        }
        doc.onPendingChange = { [weak self, weak doc] in
            if let doc { self?.sessionChanged(doc) }
        }
        ctx.approvePlan = { [weak self, weak doc] callID, plan in
            await withCheckedContinuation { cont in
                Task { @MainActor in
                    guard let doc else { cont.resume(returning: .keepPlanning(nil)); return }
                    doc.plan = PendingPlan(callID: callID, plan: plan)
                    doc.planAnswer = cont
                    self?.sessionChanged(doc)
                    self?.planProposed(doc)
                }
            }
        }
        ctx.openPage = { [weak self, weak doc] _, url, screenshot in
            guard let self, let doc else { return PageView(url: url.absoluteString, error: "the chat was closed") }
            return await self.agentOpenPage(doc, url, screenshot: screenshot)
        }
        ctx.readTerminal = { [weak self, weak doc] which, lines in
            await MainActor.run {
                guard let self, let doc else { return nil }
                return self.terminalReport(doc, which: which, lines: lines)
            }
        }
        ctx.onOutput = { [weak doc] id, chunk in
            Task { @MainActor in doc?.toolOutputs[id, default: ""] += chunk }
        }
        ctx.askUser = { [weak self, weak doc] callID, questions in
            await withCheckedContinuation { cont in
                Task { @MainActor in
                    guard let doc else { cont.resume(returning: nil); return }
                    doc.question = PendingQuestion(callID: callID, questions: questions)
                    doc.questionAnswer = cont
                    self?.sessionChanged(doc)
                }
            }
        }
        ctx.seedTodos(doc.todos)
        ctx.seedReads(doc.readStamps)
        doc.todoStepStarted = nil
        doc.requestStarted = Date()
        doc.engine = nil
        if llm.fallbackRuns[key] == nil, llm.switchTasks[key] == nil { llm.gpuNotes[key] = nil }
        llm.lastActivity = Date()
        // The first assistant message takes the reply's place (a retry's sibling); the rest follow it.
        var start = ChatTurn(role: .assistant, text: "", model: key.modelID)
        start.effort = doc.transcript.reasoningEffort
        if setup.character { start.speaker = setup.speaker }
        add(start)
        doc.liveTurnID = start.id
        let st = AgentRunState(turn: start.id, inline: config.inlineThinking)
        doc.task = Task { @MainActor [weak self, weak doc] in
            guard let doc else { return }
            @MainActor func publish() { st.publish(into: doc) }
            // One system message: the chat's own prompt, the agent's, and the chat features.
            let own = await setup.system()
            let system = setup.character ? own : plain ? ChatPrompt.system(user: sent.systemPrompt, tools: callsTools)
                : [sent.systemPrompt ?? "", own, ChatPrompt.section(tools: callsTools)]
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
            doc.contextOverhead = TokenEstimate.text(system) + toolTokens
            do {
                let media = try await self?.mediaURLs(sent, doc: doc, vision: vision, client: client) ?? [:]
                var history = setup.group
                    ? sent.messages(system: false, image: { media[$0] }, speaker: setup.speaker, others: setup.others)
                    : sent.messages(system: false) { media[$0] }
                if let nudge = setup.nudge { history.append(.user(nudge)) }
                // A history that already fills most of the context: summarize all but the last message first.
                if let limit, history.count >= 2, Double(Compactor.estimate(history)) > 0.75 * Double(limit),
                   let lastUser = sent.turns.last(where: { $0.role == .user && $0.summary != true }),
                   let summary = try? await Compactor.summarize(client: client.chat, model: key.modelID,
                                                                messages: [.system(system)] + history.dropLast(), limit: limit,
                                                                system: setup.summarySystem ?? Compactor.summarySystem) {
                    var t = ChatTurn(role: .user, text: summary + "\n\n## The latest message\n" + lastUser.textForModel)
                    t.summary = true
                    // The summary goes between the last message and the reply being written.
                    if let parent = doc.transcript.turn(start.id)?.parent {
                        doc.transcript.activeLeaf = parent
                        doc.transcript.append(t)
                        doc.transcript.update(start.id) { $0.parent = t.id }
                        doc.transcript.select(start.id)
                    }
                    history = [.user(ChatTurn.summaryPrefix + t.text)]
                }
                let outcome = try await AgentLoop.run(
                    client: setup.chatOverride ?? client.chat, messages: [.system(system)] + history, config: config, context: ctx,
                    ask: { [weak self, weak doc] request in
                        // The "controlling" panel waits for the user's answer: nothing is being controlled yet.
                        let ui = Self.uiControlTools.contains(request.call.name)
                        if ui { await MainActor.run { UIControlPanel.shared.hide() } }
                        let answer: PermissionAnswer = await withCheckedContinuation { cont in
                            Task { @MainActor in
                                guard let doc else { cont.resume(returning: .deny); return }
                                doc.permissionAnswer = cont
                                doc.permission = request
                                self?.sessionChanged(doc)
                            }
                        }
                        if ui, answer != .deny {
                            await MainActor.run {
                                guard let doc else { return }
                                let recording = request.call.name == "ui_record"
                                UIControlPanel.shared.show(app: request.preview.appName ?? "an app",
                                                           verb: recording ? "recording" : "controlling") { self?.stopReply(doc) }
                            }
                        }
                        return answer
                    },
                    rulesChanged: { [weak doc] rules in
                        await MainActor.run {
                            doc?.transcript.allowEdits = rules.edits
                            doc?.transcript.allowCommands = rules.commandPrefixes
                            doc?.transcript.allowRuns = rules.runs ? true : nil
                            doc?.transcript.allowDomains = rules.domains.isEmpty ? nil : rules.domains
                            doc?.transcript.allowObserveApps = rules.observeApps.isEmpty ? nil : rules.observeApps
                            doc?.transcript.allowControlApps = rules.controlApps.isEmpty ? nil : rules.controlApps
                        }
                    },
                    modeChanged: { [weak doc] m in await MainActor.run { doc?.mode = m } },
                    events: { event in
                        await MainActor.run {
                            switch event {
                            case .assistantStarted:
                                if !st.first {
                                    var t = ChatTurn(role: .assistant, text: "", model: key.modelID)
                                    t.effort = doc.transcript.reasoningEffort
                                    if setup.character { t.speaker = setup.speaker }
                                    doc.transcript.append(t)
                                    st.turn = t.id
                                    doc.liveTurnID = t.id
                                }
                                st.first = false
                                st.reset()
                            case .delta(let e):
                                st.acc.add(e)
                                switch e {
                                case .status(let s):
                                    doc.engine = s
                                    st.engineState(s.state)
                                case .reasoning:
                                    if st.thinkStart == nil { st.thinkStart = Date() }
                                    doc.engine = nil
                                    st.engineState("ready")
                                case .content, .toolCall:
                                    st.engineState("ready")
                                    if st.thinkStart != nil, st.thinkEnd == nil { st.thinkEnd = Date() }
                                    doc.engine = nil
                                    // The Studio agent's orb "talks" while its text streams in.
                                    if case .content = e, doc.isStudio { self?.studio.talked(.architect) }
                                default: break
                                }
                                if Date().timeIntervalSince(st.lastPublish) > 0.05 {
                                    st.lastPublish = Date()
                                    publish()
                                }
                            case .assistantFinished:
                                st.acc.finish()
                                publish()
                            case .toolStarted(let call, let preview):
                                var t = ChatTurn(role: .tool, text: "", toolCallID: call.id)
                                t.toolTitle = preview.title
                                t.toolDetail = preview.detail
                                t.toolStatus = "running"
                                doc.transcript.append(t)
                                if Self.uiControlTools.contains(call.name) {
                                    let name = preview.appName ?? "an app"
                                    let start = (try? ToolArgs(json: call.arguments))?.string("action") == "start"
                                    if call.name == "ui_record", start { doc.uiRecordingApp = name }
                                    let recording = doc.uiRecordingApp != nil && call.name == "ui_record"
                                    // When the call will ask first, the panel comes up once it's allowed (`ask`).
                                    let effect: ToolEffect = call.name == "ui_record" ? .observe : .control
                                    let free = PermissionEngine.decide(effect: effect, inProject: true, app: preview.app,
                                                                       mode: doc.mode, rules: doc.rules) == .allow
                                    if free {
                                        UIControlPanel.shared.show(app: name, verb: recording ? "recording" : "controlling") {
                                            self?.stopReply(doc)
                                        }
                                    }
                                }
                            case .toolOutput:
                                break  // ctx.onOutput streams it
                            case .toolFinished(let id, let output, let status):
                                doc.readStamps = ctx.reads
                                if doc.isCoding {
                                    self?.refreshGitSoon(doc)
                                    self?.codeGraphToolFinished(doc, callID: id)
                                }
                                let shots = setup.uiTools || setup.saveImages ? self?.saveToolImages(output, doc: doc) : nil
                                if let t = doc.transcript.turns.last(where: { $0.toolCallID == id }) {
                                    doc.transcript.update(t.id) {
                                        $0.text = output.text
                                        $0.toolStatus = status.rawValue
                                        if let detail = output.detail { $0.toolDetail = detail }
                                        if let shots {
                                            if !shots.images.isEmpty { $0.images = shots.images }
                                            if !shots.files.isEmpty { $0.toolFiles = shots.files }
                                        }
                                    }
                                }
                                if setup.uiTools { self?.uiToolFinished(doc, callID: id, output: output) }
                                setup.toolFinished(id)
                                if doc.transcript.turns.contains(where: { $0.toolCalls.contains { $0.id == id && $0.name == "todo_write" } }) {
                                    let list = ctx.todos
                                    doc.liveTodos = list
                                    if let cur = list.first(where: { $0.status == "in_progress" }) {
                                        if doc.todoStepStarted?.content != cur.content { doc.todoStepStarted = (cur.content, Date()) }
                                    } else {
                                        doc.todoStepStarted = nil
                                    }
                                }
                            case .reviewed(let id, let allowed, let reason):
                                doc.reviews[id] = (allowed, reason)
                            case .compacted(let summary):
                                // The next assistant message follows the summary.
                                var t = ChatTurn(role: .user, text: summary)
                                t.summary = true
                                doc.transcript.append(t)
                            }
                        }
                    })
                if outcome == .stepLimit {
                    doc.transcript.update(st.turn) { $0.error = "Stopped after \(config.maxSteps) steps: say how to continue." }
                }
                // Nothing at all came back (no text, thinking or tool call): say so, instead of an empty bubble.
                if st.turn == start.id, let t = doc.transcript.turn(start.id), t.error == nil, t.toolCalls.isEmpty,
                   t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, (t.reasoning ?? "").isEmpty {
                    doc.transcript.update(start.id) { $0.error = "The model sent back an empty reply. Try again." }
                }
            } catch {
                st.acc.finish()
                publish()
                let message = (error is CancellationError || Task.isCancelled) ? "Stopped" : error.localizedDescription
                // The server sends a request's stats when it ends; a stopped one still used the GPU until now.
                // (Only once the GPU was running: a reply stopped while waiting for one cost nothing.)
                let engine = self?.llm.status(key)
                let price = ["ready", "stopping"].contains(engine?.state ?? "") ? engine?.usdPerSecond ?? 0 : 0
                let seconds = Date().timeIntervalSince(st.billedFrom ?? Date())
                doc.transcript.update(st.turn) {
                    $0.error = message
                    $0.ended = Date()
                    if $0.stats == nil, price > 0 {
                        $0.stats = RequestStats(seconds: seconds, usdPerSecond: price, costUSD: seconds * price)
                    }
                }
                // Tool cards still running: stopped.
                for t in doc.transcript.turns where t.role == .tool && t.toolStatus == "running" {
                    doc.transcript.update(t.id) { $0.toolStatus = "failed"; $0.text = "Stopped." }
                }
            }
            if doc.permission != nil { doc.answer(.deny) }
            if doc.question != nil { doc.answerQuestion(nil) }
            if doc.plan != nil { doc.answerPlan(.keepPlanning(nil)) }
            setup.finished()
            if setup.uiTools {
                // No recording outlives the reply.
                _ = try? await doc.uiDriver?.stopRecording()
                doc.uiRecordingApp = nil
                UIControlPanel.shared.hide()
            }
            doc.liveTurnID = nil
            doc.liveTodos = nil
            doc.todoStepStarted = nil
            doc.engine = nil
            doc.task = nil
            doc.transcript.updated = Date()
            self?.sessionChanged(doc, finished: true)
            self?.saveChat(doc)
            self?.sessionRunEnded(doc)
            self?.unloadIfHidden(doc)
            await self?.llm.refreshStatus(key)
        }
    }

    // MARK: ui_* tools

    /// The tools that move the mouse or keyboard, or record: while one runs the "controlling" panel is up.
    static let uiControlTools: Set<String> = ["ui_click", "ui_type", "ui_key", "ui_scroll", "ui_drag", "ui_record"]

    /// Keeps a ui_* result's screenshots (data URLs, as JPEG files) and recordings in the chat's files folder, and
    /// gives their names for the tool turn.
    package func saveToolImages(_ output: ToolOutput, doc: ChatDocument) -> (images: [String], files: [String]) {
        let folder = chatStore.filesFolder(doc.id)
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var images: [String] = []
        for url in output.images {
            guard let comma = url.firstIndex(of: ","), url.hasPrefix("data:"),
                  let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { continue }
            let name = UUID().uuidString + ".jpg"
            if (try? data.write(to: folder.appendingPathComponent(name))) != nil { images.append(name) }
        }
        var files: [String] = []
        for url in output.attachments {
            let inside = url.standardizedFileURL.deletingLastPathComponent().path == folder.standardizedFileURL.path
            if inside {
                files.append(url.lastPathComponent)
            } else {
                let dest = folder.appendingPathComponent(url.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: url, to: dest) }
                if fm.fileExists(atPath: dest.path) { files.append(url.lastPathComponent) }
            }
        }
        return (images, files)
    }

    /// After a ui_* call: the panel goes away (a recording keeps it until it stops) and a missing permission gets its
    /// setup card.
    func uiToolFinished(_ doc: ChatDocument, callID: String, output: ToolOutput) {
        let call = doc.transcript.turns.lazy.flatMap(\.toolCalls).first { $0.id == callID }
        if let call, Self.uiControlTools.contains(call.name) {
            let stop = (try? ToolArgs(json: call.arguments))?.string("action") == "stop"
            if call.name == "ui_record", stop || output.isError { doc.uiRecordingApp = nil }
            if let app = doc.uiRecordingApp {
                UIControlPanel.shared.show(app: app, verb: "recording") { [weak self] in self?.stopReply(doc) }
            } else {
                UIControlPanel.shared.hide()
            }
        }
        if output.isError {
            if output.text.hasPrefix(UITools.needsAccessibility) { doc.uiAccessNeeded = .accessibility }
            else if output.text.hasPrefix(UITools.needsScreenRecording) { doc.uiAccessNeeded = .screenRecording }
        }
    }

    // MARK: session

    /// The recent chats and the one in front, for the next launch (transcripts are saved after each reply).
    func saveOpenChats() {
        guard persistSettings, !Self.isAutomatedRun else { return }
        let ids = chats.filter { $0.isRecent && !$0.transcript.turns.isEmpty }.map(\.id.uuidString)
        UserDefaults.standard.set(ids, forKey: "openChats")
        UserDefaults.standard.set(activeChatID?.uuidString, forKey: "activeChat")
    }

    func restoreOpenChats() {
        reloadChats()
        charactersModel.reloadCharacters()
        guard persistSettings, !Self.isAutomatedRun else { return }
        for s in UserDefaults.standard.stringArray(forKey: "openChats") ?? [] {
            if let id = UUID(uuidString: s), var t = chatStore.load(id) {
                t.stopRunningTools()
                chats.append(ChatDocument(transcript: t))
            }
        }
        if let s = UserDefaults.standard.string(forKey: "activeChat"), let id = UUID(uuidString: s),
           chats.contains(where: { $0.id == id }) {
            activeChatID = id
        }
    }
}

/// What an agent chat runs with: its tools, the folder they work in, its system prompt, and what to do after a reply.
package struct AgentSetup {
    var tools: [any AgentTool]
    var root: URL
    var system: @MainActor () async -> String
    package var finished: @MainActor () -> Void = {}
    /// A scripted model in place of the server's (smoke tests).
    var chatOverride: (any ChatStreaming)?
    /// After each tool call (its call id), while the reply runs.
    var toolFinished: @MainActor (String) -> Void = { _ in }
    /// Folders (skills') the tools may read besides the project.
    var readRoots: [URL] = []
    /// A coding chat: its file changes are checkpointed and its background commands tracked.
    var coding = false
    /// The `ui_*` tools are in `tools`: the run gives them a driver.
    var uiTools = false
    /// Tool results' images are saved with the chat (their step rows show them).
    package var saveImages = false
    /// A character chat: no chat tools, `system` is the whole prompt, replies are written by `speaker`.
    var character = false
    var speaker: UUID?
    var temperature: Double?
    var topP: Double?
    /// The compaction prompt (nil: the coding one).
    var summarySystem: String?
    /// A group character chat: the history as `speaker` sees it, the others' replies as user lines (`others`).
    var group = false
    var others: (ChatTurn) -> String? = { _ in nil }
    /// A note for the model after the history, not kept in the chat (a character writing first).
    var nudge: String?

    package init(tools: [any AgentTool], root: URL, system: @escaping @MainActor () async -> String) {
        self.tools = tools
        self.root = root
        self.system = system
    }
}

/// The agent run's bookkeeping, shared by its event handler (a reference, so concurrent closures can update it; they
/// all run on the main actor).
final class AgentRunState: @unchecked Sendable {
    var turn: UUID
    var first = true
    var acc: ReplyAccumulator
    var thinkStart: Date?
    var thinkEnd: Date?
    var lastPublish = Date.distantPast
    let inline: Bool

    init(turn: UUID, inline: Bool) {
        self.turn = turn
        self.inline = inline
        acc = ReplyAccumulator(inlineThinking: inline)
    }

    /// When this request went out.
    var requestStart = Date()
    /// Whether it waited for a GPU ("starting"), and when one began running: a stopped reply gets no stats from the
    /// server, so its cost is estimated from `billedFrom` (a wait for a GPU isn't billed).
    var waitedForGPU = false
    var gpuSince: Date?
    var billedFrom: Date? { waitedForGPU ? gpuSince : requestStart }

    func engineState(_ state: String) {
        if state == "starting" { if gpuSince == nil { waitedForGPU = true } } else if gpuSince == nil { gpuSince = Date() }
    }

    func reset() {
        acc = ReplyAccumulator(inlineThinking: inline)
        requestStart = Date()
        waitedForGPU = false
        gpuSince = nil
        thinkStart = nil
        thinkEnd = nil
    }

    @MainActor func publish(into doc: ChatDocument) {
        let acc = acc, start = thinkStart, end = thinkEnd
        let (text, followUps) = FollowUps.split(acc.content, streaming: !acc.finished)
        doc.transcript.update(turn) { t in
            t.text = text
            t.followUps = followUps.isEmpty ? nil : followUps
            t.reasoning = acc.reasoning.isEmpty ? nil : acc.reasoning
            t.toolCalls = acc.tools.calls
            t.stats = acc.stats
            if let start { t.thinkingSeconds = (end ?? Date()).timeIntervalSince(start) }
        }
    }
}
