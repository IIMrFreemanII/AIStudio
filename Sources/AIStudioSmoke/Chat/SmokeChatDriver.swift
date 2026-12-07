import Agent
import AIStudioAppCore
import ChatKit
import Foundation
import LLMClient
import NodesRemote

/// The local model setup and teardown shared by the real-model smokes and the agent evals.
@MainActor enum SmokeLocalModel {
    /// Starts the local server, installs `gguf` as `id` (context 32768, then 16384) and waits until it is installed.
    static func install(_ model: AppModel, gguf: String, id: String = "smoke-local",
                        say: (String) -> Void) async -> (key: LLMKey, efforts: [String])? {
        let server = LocalServer.shared
        let llm = model.llm
        let key = LLMKey(serverID: LocalMacSource.serverID, modelID: id)
        guard server.available else { say("FAIL: uv or the server sources are missing"); return nil }
        guard server.llamaServer != nil else { say("FAIL: no llama-server found (AISTUDIO_LLAMA_SERVER or the built llama.cpp copy)"); return nil }
        guard FileManager.default.fileExists(atPath: gguf) else { say("FAIL: no such file \(gguf)"); return nil }
        let modelURL = URL(fileURLWithPath: gguf)
        let projURL = GGUFLink.siblingProjector(of: modelURL)
        // The app may be starting the server itself at launch; start() returns at once then, so wait for it.
        var started = false
        var lastError = ""
        for _ in 0..<90 where !started {
            do { _ = try await server.ensureRunning(); started = true } catch {
                lastError = "\(error.localizedDescription) (state \(server.state))"
                if case .failed = server.state { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        guard started else { say("FAIL: the server didn't start: \(lastError)"); await stop(model, key: key); return nil }
        let sid = LocalMacSource.serverID
        await llm.refresh(sid)
        guard let client = llm.client(sid) else { say("FAIL: no client for This Mac"); await stop(model, key: key); return nil }
        // A run that ended early can leave its registration behind (the install would answer 409): take it out first.
        if llm.model(key) != nil {
            try? await client.remove(id)
            await llm.refresh(sid)
            say("removed a leftover \(id) registration")
        }
        var installed = false
        for context in [32768, 16384] where !installed {
            do {
                _ = try await client.install(LLMInstallRequest(url: GGUFLink.make(model: modelURL, mmproj: projURL), id: id, context: context))
            } catch { say("install with context \(context) failed: \(error.localizedDescription)"); continue }
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                await llm.refresh(sid)
                if llm.model(key)?.installed == true { installed = true; break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if installed { say("installed with context \(llm.model(key)?.context ?? context)") }
        }
        guard installed else { say("FAIL: the model didn't install"); await stop(model, key: key); return nil }
        return (key, llm.model(key)?.efforts ?? [])
    }

    /// Stops the model, takes its registration out (the weights are hard links to the GGUF: nothing real is deleted),
    /// stops the server and removes the temporary server folder.
    static func stop(_ model: AppModel, key: LLMKey) async {
        let server = LocalServer.shared
        await model.llm.stop(key)
        if let client = model.llm.client(key.serverID) { try? await client.remove(key.modelID) }
        server.stop()
        if server.root.lastPathComponent.hasPrefix("aistudio-local-llm-") { try? FileManager.default.removeItem(at: server.root) }
    }
}

/// Opens coding chats, sends messages and reads the turns back, for the real-model smokes and the agent evals.
@MainActor final class SmokeChatDriver {
    let chats: ChatsModel
    private(set) var docs: [ChatDocument] = []
    private var answerers: [Task<Void, Never>] = []
    /// Chats the driver didn't make (a 3D object's, the Studio agent's): their replies are stopped, they are never deleted here.
    private var adopted: [ChatDocument] = []

    init(chats: ChatsModel) { self.chats = chats }

    /// A new coding chat on `project` with `mode` (and `effort` when given); an answerer allows every permission ask.
    func openCodingChat(project: URL, key: LLMKey, mode: PermissionMode = .bypass, effort: String? = nil) -> ChatDocument {
        let d = chats.newCodingChat(project: project, model: key)
        d.mode = mode
        if let effort { d.reasoningEffort = effort }
        docs.append(d)
        answerers.append(Task { @MainActor in
            while !Task.isCancelled {
                if let r = d.permission { _ = r; d.answer(.allowAlways) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        })
        return d
    }

    /// An existing agent chat set up for a run: the model, `mode` and `effort`, and an answerer that allows every
    /// permission ask. The caller deletes the chat (with its object or conversation).
    func adopt(_ d: ChatDocument, key: LLMKey, mode: PermissionMode, effort: String? = nil) -> ChatDocument {
        d.transcript.serverID = key.serverID
        d.transcript.modelID = key.modelID
        d.mode = mode
        if let effort { d.reasoningEffort = effort }
        adopted.append(d)
        answerers.append(Task { @MainActor in
            while !Task.isCancelled {
                if let r = d.permission { _ = r; d.answer(.allowAlways) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        })
        return d
    }

    /// Sends a message; returns the turns it added and whether it timed out (the reply is stopped then).
    func send(_ d: ChatDocument, _ text: String, limit: TimeInterval = 600) async -> (turns: [ChatTurn], timedOut: Bool) {
        let before = d.transcript.turns.count
        d.draft = text
        chats.send(d)
        let start = Date()
        var timedOut = false
        while d.isStreaming {
            if Date().timeIntervalSince(start) > limit { timedOut = true; chats.stopReply(d); break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if timedOut { for _ in 0..<50 where d.isStreaming { try? await Task.sleep(nanoseconds: 100_000_000) } }
        return (Array(d.transcript.turns.dropFirst(before)), timedOut)
    }

    static func toolNames(_ turns: [ChatTurn]) -> [String] { turns.flatMap { $0.toolCalls.map(\.name) } }
    static func results(_ turns: [ChatTurn], _ name: String) -> [ChatTurn] {
        let ids = Set(turns.flatMap { $0.toolCalls }.filter { $0.name == name }.map(\.id))
        return turns.filter { $0.role == .tool && ($0.toolCallID.map(ids.contains) ?? false) }
    }
    static func blob(_ t: ChatTurn) -> String { [t.text, t.toolTitle ?? "", t.toolDetail ?? ""].joined(separator: "\n") }
    static func reply(_ turns: [ChatTurn]) -> String { turns.last { $0.role == .assistant && $0.notice == nil }?.text ?? "" }

    /// Stops running replies and the answerers; with `deleteChats` also deletes every chat this driver opened.
    /// Returns how many chats it deleted.
    @discardableResult
    func cleanup(deleteChats: Bool) -> Int {
        for d in docs + adopted where d.isStreaming { chats.stopReply(d) }
        adopted = []
        for a in answerers { a.cancel() }
        answerers = []
        var n = 0
        if deleteChats {
            for d in docs { chats.deleteChat(d.id); n += 1 }
            docs = []
        }
        return n
    }
}
