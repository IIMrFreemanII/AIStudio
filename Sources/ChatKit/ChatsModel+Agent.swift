import Agent
import AIStudioLibrary
import AppKit
import ClaudeEngine
import Foundation
import LLMClient
import NodesRemote

/// Coding-agent extras: skills and the web search key, checkpoints and rewinding, compacting the conversation.
extension ChatsModel {
    // MARK: settings

    /// Skills the user turned off (by name).
    package var disabledSkills: Set<String> {
        get { Set(AppDefaults.shared.stringArray(forKey: "disabledSkills") ?? []) }
        set {
            guard host.persistSettings, !Self.isAutomatedRun else { return }
            AppDefaults.shared.set(newValue.sorted(), forKey: "disabledSkills")
        }
    }

    /// Whether agents keep a memory across chats (`memory_*` tools and the index in the system prompt).
    package var memoryEnabled: Bool {
        get { AppDefaults.shared.object(forKey: "agentMemory") as? Bool ?? true }
        set {
            guard host.persistSettings, !Self.isAutomatedRun else { return }
            AppDefaults.shared.set(newValue, forKey: "agentMemory")
        }
    }

    /// The memory a chat uses: its project's (coding), or the one Studio, 3D object and prompt chats share; nil when
    /// memory is off or the chat isn't an agent chat.
    package func memoryStore(for doc: ChatDocument) -> MemoryStore? {
        guard memoryEnabled, let kind = doc.agentKind else { return nil }
        switch kind {
        case .coding: return doc.projectURL.map { MemoryStore.project($0) }
        case .studio, .object, .prompt: return MemoryStore.studio()
        }
    }

    /// The memory's folder in Finder, made if missing.
    package static func showMemoryFolder(_ store: MemoryStore) {
        try? FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([store.folder])
    }

    /// The Brave Search API key (saved in `TokenFile`), which `web_search` needs.
    package var searchAPIKey: String? {
        guard let k = ConnectionToken.read("brave-search"), !k.isEmpty else { return nil }
        return k
    }

    package func setSearchAPIKey(_ key: String) {
        ConnectionToken.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: "brave-search",
                             persist: !Self.isAutomatedRun)
    }

    /// The skills a chat of kind `agent` (in `root`, for coding) can use: bundled, ~/.claude/skills, personal, the
    /// project's, minus the turned-off ones.
    package func loadSkills(root: URL?, agent: AgentKind? = .coding) -> [Skill] {
        BundledSkills.install(CodingSkills.all)
        return SkillStore.load(root: root, disabled: disabledSkills, agent: agent)
    }

    /// The model's context length in tokens, when the server says.
    package func contextLimit(for key: LLMKey) -> Int? {
        guard let c = llm.model(key)?.context, c > 0 else { return nil }
        return c
    }

    // MARK: checkpoints and rewind

    /// Where the chat's file checkpoints are kept (made on first use).
    func checkpoints(for doc: ChatDocument) -> CheckpointStore {
        if let s = doc.checkpointStore { return s }
        let s = CheckpointStore(folder: chatStore.filesFolder(doc.id).appendingPathComponent("checkpoints"))
        doc.checkpointStore = s
        return s
    }

    /// The user messages on the shown branch from `id` on (the ones whose file changes a rewind undoes).
    func userTurns(from id: UUID, in doc: ChatDocument) -> Set<UUID> {
        let shown = doc.transcript.turns
        guard let i = shown.firstIndex(where: { $0.id == id }) else { return [] }
        return Set(shown[i...].filter { $0.role == .user && $0.summary != true }.map(\.id))
    }

    /// Opens the rewind card for a message, with the files that would be restored.
    package func prepareRewind(_ doc: ChatDocument, to id: UUID) {
        guard !doc.isStreaming else { return }
        doc.rewindTarget = id
        doc.rewindFiles = nil
        let turns = userTurns(from: id, in: doc)
        let store = checkpoints(for: doc)
        Task { @MainActor [weak doc] in
            let files = await store.changedPaths(in: turns)
            guard let doc, doc.rewindTarget == id else { return }
            doc.rewindFiles = files
        }
    }

    /// Goes back to before the message `rewindTarget`: its files (and later ones) put back, and/or the chat shown up to
    /// it (the message goes back in the field; the old messages stay as a branch).
    package func rewind(_ doc: ChatDocument, files: Bool, chat: Bool) {
        guard let id = doc.rewindTarget, !doc.isStreaming, let target = doc.transcript.turn(id) else {
            doc.rewindTarget = nil
            doc.rewindFiles = nil
            return
        }
        let turns = userTurns(from: id, in: doc)
        let store = checkpoints(for: doc)
        doc.rewindTarget = nil
        doc.rewindFiles = nil
        Task { @MainActor [weak self, weak doc] in
            guard let self, let doc else { return }
            if files {
                do {
                    let result = try await store.restore(turns: turns)
                    if !result.skipped.isEmpty {
                        doc.attachNote = "Not restored (too large): " + result.skipped.map(\.lastPathComponent).joined(separator: ", ")
                    }
                } catch {
                    doc.attachNote = "Couldn't restore the files: \(error.localizedDescription)"
                }
                // The Changes pane and branch chip show the restored files now, not at the next refresh.
                self.refreshGitSoon(doc)
            }
            if chat {
                doc.draft = target.text
                doc.transcript.activeLeaf = target.parent
                doc.liveTodos = nil
                doc.editingTurnID = nil
            }
            doc.transcript.updated = Date()
            try? self.chatStore.save(doc.transcript)
            self.reloadChats()
        }
    }

    // MARK: compacting

    /// Replaces the conversation so far, for the model, with a summary (the Compact button, `/compact`).
    package func compact(_ doc: ChatDocument) {
        guard !doc.isStreaming, !doc.compacting, !doc.transcript.turns.isEmpty,
              let key = doc.modelKey, let client = llm.client(key.serverID) else { return }
        doc.compacting = true
        let history = doc.transcript.messages(system: false)
        let limit = contextLimit(for: key)
        llm.lastActivity = Date()
        doc.task = Task { @MainActor [weak self, weak doc] in
            guard let doc else { return }
            do {
                let summary = try await Compactor.summarize(client: client.chat, model: ClaudeSource.helperModel(for: key), messages: history,
                                                            limit: limit)
                try Task.checkCancellation()
                var t = ChatTurn(role: .user, text: summary)
                t.summary = true
                doc.transcript.append(t)
                doc.instructionTracker.reset()
                doc.transcript.loadedTools = nil  // the schemas left with the old messages
            } catch is CancellationError {
                // Stopped: nothing changes.
            } catch {
                var t = ChatTurn(role: .assistant, text: "")
                t.error = "Couldn't compact: \(error.localizedDescription)"
                doc.transcript.append(t)
            }
            doc.compacting = false
            doc.task = nil
            doc.transcript.updated = Date()
            self?.saveChat(doc)
        }
    }

    // MARK: skills

    /// A new personal skill from a template, revealed in Finder.
    package func newPersonalSkill() {
        let fm = FileManager.default
        let base = SkillStore.personalFolder
        var folder = base.appendingPathComponent("new-skill", isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: folder.path) {
            folder = base.appendingPathComponent("new-skill-\(n)", isDirectory: true)
            n += 1
        }
        let file = folder.appendingPathComponent("SKILL.md")
        let template = """
        ---
        name: \(folder.lastPathComponent)
        description: One sentence: what this skill does and when the agent should use it.
        ---

        Write the instructions here, in Markdown. The agent reads them when it loads the skill (or when you type
        /\(folder.lastPathComponent) in a coding chat). A skill is a folder with this SKILL.md; put scripts or
        reference files beside it and mention them by relative path.

        """
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try template.write(to: file, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            NSSound.beep()
        }
    }

    /// The personal skills folder, made if missing, in Finder.
    package func showPersonalSkillsFolder() {
        let folder = SkillStore.personalFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}
