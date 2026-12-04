import Agent
import AIStudioAppCore
import AppKit
import ChatKit
import ClaudeEngine
import Foundation
import LLMClient

extension SmokeTest {
    /// `--smoke-claude-real`: the real `claude` CLI on the user's subscription, with the token saved in Settings ›
    /// Claude (read by the app; never printed). Uses Haiku to spend little. Covers a plain chat and its follow-up, a
    /// picture, a retry, a coding chat with tools and the permission card, an effort change (restart with --resume),
    /// a helper's one-shot and Stop. Prints the time each step took. Set `AISTUDIO_CLAUDE_LOG` to keep the raw lines.
    static func runClaudeReal(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-claude-real] \(s)"); fflush(stdout) }
        LLMCatalog.recheckClaude()
        guard ClaudeCode.cli != nil else { say("no claude CLI"); return false }
        guard ClaudeCode.launch.token() != nil else { say("no token saved (Settings › Claude)"); return false }
        let haiku = LLMKey(serverID: ClaudeSource.serverID, modelID: ClaudeSource.helperModel)
        var ok = true
        func expect(_ c: Bool, _ what: String) { if !c { say("FAIL: \(what)"); ok = false } }

        func send(_ doc: ChatDocument, _ text: String, limit: TimeInterval = 240) async -> (ChatTurn?, TimeInterval) {
            doc.draft = text
            let start = Date()
            model.chatsModel.send(doc)
            try? await Task.sleep(nanoseconds: 200_000_000)
            while doc.isStreaming, Date().timeIntervalSince(start) < limit { try? await Task.sleep(nanoseconds: 100_000_000) }
            return (doc.transcript.turns.last, Date().timeIntervalSince(start))
        }
        func show(_ t: ChatTurn?) -> String { t.map { $0.error.map { "ERROR \($0)" } ?? String($0.text.prefix(160)) } ?? "none" }

        // 1. A plain chat, then a follow-up on the same process.
        let chat = model.chatsModel.newChat(model: haiku)
        let (r1, s1) = await send(chat, "Reply with exactly the word: pong")
        say(String(format: "plain chat (%.1f s): %@", s1, show(r1)))
        expect(r1?.error == nil && r1?.text.lowercased().contains("pong") == true, "plain reply says pong")
        let live = ClaudeCode.liveSessions
        let (r2, s2) = await send(chat, "Now reply with exactly the word: ping")
        say(String(format: "follow-up (%.1f s): %@", s2, show(r2)))
        expect(r2?.error == nil && r2?.text.lowercased().contains("ping") == true, "follow-up says ping")
        expect(ClaudeCode.liveSessions <= live, "the follow-up reused the chat's process (\(live) → \(ClaudeCode.liveSessions))")

        // 2. A picture.
        let png = FileManager.default.temporaryDirectory.appendingPathComponent("claude-red.png")
        let img = NSImage(size: NSSize(width: 256, height: 256))
        img.lockFocus(); NSColor.systemRed.setFill(); NSRect(x: 0, y: 0, width: 256, height: 256).fill(); img.unlockFocus()
        if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: png)
        }
        if let why = model.chatsModel.attach([png], to: chat) { say("attach: \(why)") }
        let (r3, s3) = await send(chat, "What is the main colour of the attached picture? One word.")
        say(String(format: "picture (%.1f s): %@", s3, show(r3)))
        expect(r3?.error == nil && r3?.text.lowercased().contains("red") == true, "sees the red picture")

        // 3. A retry: a history the process hasn't seen, so a new session seeded with the transcript.
        if let last = chat.transcript.turns.last(where: { $0.role == .assistant }) {
            let start = Date()
            model.chatsModel.regenerate(chat, last.id)
            try? await Task.sleep(nanoseconds: 200_000_000)
            while chat.isStreaming, Date().timeIntervalSince(start) < 240 { try? await Task.sleep(nanoseconds: 100_000_000) }
            let r = chat.transcript.turns.last
            say(String(format: "retry (%.1f s): %@", Date().timeIntervalSince(start), show(r)))
            expect(r?.error == nil && r?.text.isEmpty == false, "retry answers")
        }

        // 4. A coding chat: write_file behind the permission card, read_file, then an effort change.
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("claude-real-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = await ShellRunner().run("git init -q && echo '# Claude smoke' > README.md", cwd: repo)
        let code = model.chatsModel.newCodingChat(project: repo, model: haiku)
        code.mode = .ask
        var asked: [String] = []
        let answerer = Task { @MainActor in
            while !Task.isCancelled {
                if let r = code.permission { asked.append(r.call.name); code.answer(.allow) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let (r4, s4) = await send(code, "Use the write_file tool to create hello.txt containing exactly the text: hi from claude\nThen use read_file to read it back and tell me what it says.", limit: 300)
        let written = (try? String(contentsOf: repo.appendingPathComponent("hello.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tools = code.transcript.turns.filter { $0.role == .tool }
        say(String(format: "coding (%.1f s): asked %@, tools %@, file \"%@\", reply: %@", s4, asked.description,
                   tools.map { "\($0.toolTitle ?? "?"):\($0.toolStatus ?? "?")" }.description, written ?? "missing", show(r4)))
        expect(written == "hi from claude", "hello.txt written")
        expect(asked.contains("write_file"), "the write asked first (Ask mode)")
        expect(!tools.isEmpty && tools.allSatisfy { $0.toolStatus == "done" }, "tool calls done")
        expect(r4?.error == nil, "coding reply has no error")

        code.transcript.reasoningEffort = "high"
        let (r5, s5) = await send(code, "What does hello.txt say? Answer in a few words, without tools.")
        say(String(format: "effort change (%.1f s): %@", s5, show(r5)))
        expect(r5?.error == nil && r5?.text.lowercased().contains("hi from claude") == true, "remembers after --resume")
        answerer.cancel()

        // 5. A helper's one-shot (no tools, no session kept).
        if let client = model.llm.client(ClaudeSource.serverID) {
            let start = Date()
            do {
                let msg = try await GitDrafts.commitMessage(client: client.chat, model: ClaudeSource.helperModel,
                                                            diff: "+hi from claude\n", log: ["Add README"])
                say(String(format: "commit draft (%.1f s): %@", Date().timeIntervalSince(start), String(msg.prefix(80))))
                expect(!msg.isEmpty, "commit draft")
            } catch { say("commit draft failed: \(error.localizedDescription)"); ok = false }
        }

        // 6. Stop mid-reply.
        let before = ClaudeCode.liveSessions
        chat.draft = "Count from 1 to 400, one number per line, nothing else."
        model.chatsModel.send(chat)
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        model.chatsModel.stopReply(chat)
        let stopStart = Date()
        while chat.isStreaming, Date().timeIntervalSince(stopStart) < 10 { try? await Task.sleep(nanoseconds: 100_000_000) }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        say("stop: streaming \(chat.isStreaming), processes \(before) → \(ClaudeCode.liveSessions)")
        expect(!chat.isStreaming, "Stop ends the reply")

        ClaudeCode.shutdown()
        say(ok ? "passed" : "FAILED")
        return ok
    }
}
