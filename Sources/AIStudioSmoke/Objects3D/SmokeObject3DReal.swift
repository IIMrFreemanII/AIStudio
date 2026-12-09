import AIStudioAppCore
import AIStudioLibrary
import Agent
import CharacterCore
import Foundation
import LLMClient
import MovieCore

extension SmokeTest {
    /// `--smoke-object3d-real "<first message>" [--then "<message>"]... [--object-llm <model id>] [--object-name <name>]
    /// [--object-auto-run] [--smoke-real-out <dir>]`: a real run of the 3D object's agent on the first saved GPU server
    /// (the prompt engine's vision LLM, MiniMax H3 Image, Hunyuan3D, mesh-ops). The test plays the user: it sends each
    /// message and waits for the reply. Without `--object-auto-run` the first cost sheet is printed and declined; with it,
    /// every sheet is pressed (only after the user approved the spend). The object stays in the library to look at.
    /// Put `--object-auto-run` last: AppKit reads `-key value` pairs from the arguments, so a bare flag before another
    /// flag swallows it, the value left over is taken as a file to open, and the launch then shows no window.
    static func runObject3DReal(_ model: AppModel, message: String) async -> Bool {
        func say(_ s: String) { print("[object3d-real] \(s)"); fflush(stdout) }
        let started = Date()
        func stamp() -> String { String(format: "%4.0fs", Date().timeIntervalSince(started)) }
        guard let server = await savedGPUServer(model) else { say("no saved GPU server with a token"); return false }
        await model.llm.refresh(server)
        let id = argument("--object-llm") ?? PromptEngineLLM.preferred
        guard model.llm.listings[server]?.models.contains(where: { $0.id == id && $0.installed != false }) == true else {
            say("the server has no model \(id)")
            return false
        }
        let key = LLMKey(serverID: server, modelID: id)
        let autoRun = CommandLine.arguments.contains("--object-auto-run")
        var messages = [message]
        let args = CommandLine.arguments
        for (i, a) in args.enumerated() where a == "--then" && i + 1 < args.count { messages.append(args[i + 1]) }

        let doc = model.objects3D.newObject3D(name: argument("--object-name") ?? "Real run", brief: nil)
        guard let chat = doc.chat else { say("the object has no agent chat"); return false }
        model.chatsModel.setModel(key, for: chat)
        say("object \(doc.id.uuidString.prefix(8)) at \(doc.folder.path), LLM \(id)")

        final class Seen { var printed = Set<UUID>(); var job = ""; var declined = false }
        let seen = Seen()
        func short(_ s: String, _ n: Int = 400) -> String {
            let one = s.replacingOccurrences(of: "\n", with: " ⏎ ")
            return one.count > n ? String(one.prefix(n)) + "…" : one
        }
        /// Prints each turn once it's finished: turns are added when they start and filled in as they stream or run,
        /// so a turn counts as finished once a later one exists or the reply has stopped.
        func printTurns() {
            let turns = chat.transcript.turns
            for (i, t) in turns.enumerated() where !seen.printed.contains(t.id) && (i < turns.count - 1 || !chat.isStreaming) {
                seen.printed.insert(t.id)
                switch t.role {
                case .assistant:
                    if !t.text.isEmpty { say("\(stamp()) agent: \(short(t.text, 1200))") }
                    for c in t.toolCalls { say("\(stamp()) → \(c.name) \(short(c.arguments, 600))") }
                    if let e = t.error { say("\(stamp()) agent error: \(e)") }
                case .tool:
                    let name = turns.flatMap(\.toolCalls).first { $0.id == t.toolCallID }?.name ?? "tool"
                    say("\(stamp()) ← \(name): \(short(t.text, 900))" + (t.images.isEmpty ? "" : " [\(t.images.count) picture(s)]"))
                default: break
                }
            }
        }
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                printTurns()
                // The job line without its ticking clock, so a long wait prints once per stage.
                let job = doc.job.map { "\($0.title) — \($0.detail)" }?
                    .replacingOccurrences(of: #" \d+:\d\d$"#, with: "", options: .regularExpression) ?? ""
                if job != seen.job, !job.contains(" step ") { seen.job = job; if !job.isEmpty { say("\(stamp()) job: \(job)") } }
                if let g = doc.pendingGate {
                    say("\(stamp()) cost sheet: \(g.estimate.title) ≈ \(CostEstimate.format(g.estimate.usd))"
                        + (autoRun ? "; pressing Run" : "; declining (no --object-auto-run)"))
                    for n in g.estimate.notes { say("        note: \(n)") }
                    doc.pendingGate = nil
                    if autoRun { g.run() } else { seen.declined = true }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { watcher.cancel() }

        for m in messages {
            say("\(stamp()) user: \(m)")
            model.chatsModel.sendText(chat, m)
            let deadline = Date().addingTimeInterval(40 * 60)
            try? await Task.sleep(for: .milliseconds(300))
            while chat.isStreaming, Date() < deadline { try? await Task.sleep(for: .milliseconds(250)) }
            printTurns()
            if chat.isStreaming { say("the reply is still running after 40 min: stopping it"); model.chatsModel.stopReply(chat); break }
            if seen.declined { break }
        }
        try? await Task.sleep(for: .milliseconds(500))
        printTurns()

        // What came out.
        let p = doc.project
        say("brief: \(p.brief)")
        say("concepts: \(p.concepts.count), chosen \(p.concepts.firstIndex { $0.id == p.chosenConcept }.map { "\($0 + 1)" } ?? "none")")
        for v in p.versions {
            let size = v.size.map { $0.map { String(format: "%.0f", $0 * 100) }.joined(separator: "×") + " cm" } ?? "?"
            say("v\(v.number) \(v.origin.rawValue)\(v.parent.map { " from v\($0)" } ?? ""): \(v.note) · \(v.faces ?? 0) faces · "
                + "\(size) · textured \(v.textured ?? false) · \(CostEstimate.format(v.costUSD ?? 0)) · pins \(v.pins.count)"
                + (v.pictureViews.map { " · views \($0.joined(separator: ","))" } ?? ""))
        }
        say("views: " + (p.views.isEmpty ? "none" : p.views.map { "\($0.side.rawValue) \($0.method.rawValue)" }.joined(separator: ", "))
            + "; multi-view \(p.multiView ? "on" : "off")")
        if let e = doc.error { say("object error: \(e)") }
        let replies = chat.transcript.turns.compactMap { $0.stats?.costUSD }
        let llmSeconds = chat.transcript.turns.compactMap { $0.stats?.seconds }.reduce(0, +)
        say(String(format: "LLM replies %@ (%d requests, %.0f s); object GPU %@; %.0f s in all",
                   CostEstimate.format(replies.reduce(0, +)), replies.count, llmSeconds,
                   CostEstimate.format(p.versions.compactMap(\.costUSD).reduce(0, +)), Date().timeIntervalSince(started)))

        if let out = argument("--smoke-real-out").map({ URL(fileURLWithPath: $0) }) {
            let fm = FileManager.default
            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
            for (i, c) in p.concepts.enumerated() {
                let src = doc.url(c.file)
                try? fm.copyItem(at: src, to: out.appendingPathComponent("concept-\(i + 1).\(src.pathExtension)"))
            }
            for view in p.views {
                let src = doc.url(view.file)
                try? fm.copyItem(at: src, to: out.appendingPathComponent("view-\(view.side.rawValue).\(src.pathExtension)"))
            }
            for v in p.versions {
                try? fm.copyItem(at: doc.glbURL(v), to: out.appendingPathComponent("v\(v.number).glb"))
                if let u = doc.usdzURL(v) { try? fm.copyItem(at: u, to: out.appendingPathComponent("v\(v.number).usdz")) }
            }
            let files = model.chatsModel.chatStore.filesFolder(chat.id)
            var n = 0
            for t in chat.transcript.turns where t.role == .tool {
                let name = chat.transcript.turns.flatMap(\.toolCalls).first { $0.id == t.toolCallID }?.name ?? "tool"
                for f in t.images {
                    n += 1
                    let src = files.appendingPathComponent(f)
                    try? fm.copyItem(at: src, to: out.appendingPathComponent(String(format: "tool-%02d-%@.%@", n, name, src.pathExtension)))
                }
            }
            let lines = chat.transcript.turns.map { t -> String in
                let calls = t.toolCalls.map { "  → \($0.name) \($0.arguments)" }.joined(separator: "\n")
                return "[\(t.role.rawValue)] \(t.text)" + (calls.isEmpty ? "" : "\n" + calls)
            }
            try? lines.joined(separator: "\n\n").write(to: out.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
            say("outputs in \(out.path)")
        }
        model.objects3D.saveObject3D(doc)
        if let c = doc.chat { model.chatsModel.saveChat(c) }
        return doc.error == nil && !p.versions.isEmpty
    }
}
