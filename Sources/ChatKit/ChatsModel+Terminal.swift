import AppKit
import LLMClient
import ChatKit

/// A coding chat's terminals: opening and closing them, Add to Chat, and what `read_terminal` sees.
extension ChatsModel {
    /// Opens a terminal in the chat's project folder (its worktree for a worktree session) and shows it.
    @discardableResult
    package func newTerminal(_ doc: ChatDocument) -> TerminalSession? {
        guard let folder = doc.projectURL else { return nil }
        let session = TerminalSession(folder: folder)
        session.onAddToChat = { [weak self, weak doc, weak session] in
            guard let self, let doc, let session else { return }
            self.addTerminalToChat(doc, session)
        }
        doc.terminals.append(session)
        doc.activeTerminalID = session.id
        return session
    }

    /// Closes a terminal (its shell and what it started end).
    package func closeTerminal(_ doc: ChatDocument, _ id: UUID) {
        guard let i = doc.terminals.firstIndex(where: { $0.id == id }) else { return }
        doc.terminals[i].terminate()
        doc.terminals.remove(at: i)
        if doc.activeTerminalID == id { doc.activeTerminalID = doc.terminals.last?.id }
    }

    /// Ends all of a chat's terminals (the chat closes, the app quits).
    package func closeTerminals(_ doc: ChatDocument) {
        doc.terminals.forEach { $0.terminate() }
        doc.terminals = []
        doc.activeTerminalID = nil
    }

    /// ⌃`: shows the terminal and puts the cursor in it; from the terminal, back to the composer.
    package func toggleTerminal(_ doc: ChatDocument) {
        guard doc.isCoding else { return }
        if doc.sidePanel == .terminal, let t = doc.activeTerminal,
           t.view.window?.firstResponder === t.view {
            doc.composerFocusRequest += 1
            return
        }
        showSidePanel(doc, .terminal)
        focusTerminal(doc)
    }

    /// A command the AI suggested (a ```bash block's Run button): shows the Terminal tab and runs it there, in the
    /// shown terminal when it's waiting at its prompt, else in a new one (a program is running in it, or its shell
    /// ended). The cursor goes to the terminal, for a password or a question the command asks.
    package func runInTerminal(_ doc: ChatDocument, _ command: String) {
        guard doc.isCoding else { return }
        showSidePanel(doc, .terminal)  // makes the first terminal when there's none
        let fresh: Bool
        let session: TerminalSession
        if let t = doc.activeTerminal, t.isIdle, !t.text(lastLines: 5).isEmpty {
            session = t
            fresh = false
        } else if let t = doc.activeTerminal, t.isIdle, doc.terminals.count == 1 {
            session = t  // the one showSidePanel just made: its prompt hasn't come yet
            fresh = true
        } else {
            guard let t = newTerminal(doc) else { return }
            session = t
            fresh = true
        }
        focusTerminal(doc)
        guard fresh else { session.runCommand(command); return }
        // A new shell: wait for its prompt (typed-ahead text can be dropped while it starts), up to 5 s.
        Task { @MainActor [weak session] in
            for _ in 0..<50 {
                guard let session, session.running else { return }
                if !session.text(lastLines: 5).isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(300))
            session?.runCommand(command)
        }
    }

    /// Puts the cursor in the shown terminal (once it's in the window).
    package func focusTerminal(_ doc: ChatDocument) {
        DispatchQueue.main.async { [weak doc] in
            guard let view = doc?.activeTerminal?.view else { return }
            view.window?.makeFirstResponder(view)
        }
    }

    /// The selection, or else the last lines (without the prompt waiting under them), as a quote above the composer ("Replying to terminal output"). A quote
    /// keeps about 2,000 characters, so a long piece keeps its end (where the error usually is).
    package func addTerminalToChat(_ doc: ChatDocument, _ session: TerminalSession) {
        var text = session.selection() ?? TerminalSession.withoutTrailingPrompt(session.text(lastLines: 100))
        let room = ChatQuote.maxLength - 2
        if text.count > room { text = "…" + String(text.suffix(room)) }
        quote(doc, text, from: nil, source: "terminal output")
        doc.composerFocusRequest += 1
    }

    /// What `read_terminal` returns: a terminal's name, folder and state, then its last lines. `which` is a tab's
    /// number (from 1) or part of its title; nil: the shown one.
    package func terminalReport(_ doc: ChatDocument, which: String?, lines: Int) -> String? {
        guard !doc.terminals.isEmpty else { return nil }
        let session: TerminalSession
        if let w = which?.trimmingCharacters(in: .whitespaces), !w.isEmpty {
            if let n = Int(w), doc.terminals.indices.contains(n - 1) {
                session = doc.terminals[n - 1]
            } else if let t = doc.terminals.first(where: { $0.title.localizedCaseInsensitiveContains(w) }) {
                session = t
            } else {
                let names = doc.terminals.enumerated().map { "\($0.offset + 1). \($0.element.title)" }.joined(separator: ", ")
                return "There is no terminal “\(w)”. The terminals: \(names)."
            }
        } else {
            guard let t = doc.activeTerminal else { return nil }
            session = t
        }
        let index = (doc.terminals.firstIndex { $0 === session } ?? 0) + 1
        var head = "Terminal \(index) of \(doc.terminals.count): “\(session.title)”"
        head += " · folder \(session.directory ?? session.folder.path)"
        if !session.running { head += " · the shell has exited" + (session.exitCode.map { " (code \($0))" } ?? "") }
        return head + "\n\n" + session.text(lastLines: lines)
    }
}
