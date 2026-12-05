import AIStudioAppCore
import ChatKit
import Foundation
import LLMClient
import NodesRemote

extension SmokeTest {
    /// `--smoke-local-llm`: starts the local GPU server (uv + the repo's server/gpu, the fake engine), checks "This Mac"
    /// is a model source, installs `fake/tiny` on it, sends one chat turn, stops the server and checks it is gone.
    static func runLocalLLM(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-local-llm] \(s)"); fflush(stdout) }
        var ok = true
        func expect(_ c: Bool, _ what: String) { if !c { say("FAIL: \(what)"); ok = false } }
        let server = LocalServer.shared
        let llm = model.llm
        server.extraEnvironment = ["AISTUDIO_FAKE_LLM": "1"]
        defer { try? FileManager.default.removeItem(at: server.root) }

        guard server.available else {
            say("FAIL: uv or the server sources are missing (uv \(server.uvPath?.path ?? "none"), "
                + "server \(server.serverDir?.path ?? "none"))")
            return false
        }
        do { _ = try await server.ensureRunning() } catch { say("FAIL: the server didn't start: \(error.localizedDescription)"); return false }
        guard case .running(let port) = server.state else { say("FAIL: state is \(server.state)"); return false }
        say("running on port \(port)")
        let pid = Int32((try? String(contentsOf: server.pidFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        expect(pid > 0 && kill(pid, 0) == 0, "the pid file names a live process")

        let id = LocalMacSource.serverID
        expect(llm.servers.contains { $0.id == id }, "This Mac is a model source")
        await llm.refresh(id)
        expect(llm.errors[id] == nil, "listing failed: \(llm.errors[id] ?? "")")
        expect(llm.listings[id]?.host != nil, "the listing carries the host")
        if let h = llm.listings[id]?.host { say("host: \(h.name), \(h.memoryGB) GB, \(h.gpuGB) GB for models") }

        var mid: String?
        if let client = llm.client(id) {
            do {
                let st = try await client.install(LLMInstallRequest(url: "fake/tiny"))
                mid = st.id ?? "tiny"
            } catch { say("FAIL: install: \(error.localizedDescription)") ; ok = false }
        } else { expect(false, "no client for This Mac") }
        if let installing = mid {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                await llm.refresh(id)
                if llm.listings[id]?.models.contains(where: { $0.id == installing && $0.installed == true }) == true { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        let key = mid.map { LLMKey(serverID: id, modelID: $0) }
        expect(key.flatMap { llm.model($0)?.installed } == true, "fake/tiny installed")
        if let key, let m = llm.model(key) {
            say("model \(m.id) on \(m.gpuLabel)")
            let doc = model.chatsModel.newChat(model: key)
            doc.draft = "hello there"
            model.chatsModel.send(doc)
            let start = Date()
            while doc.isStreaming, Date().timeIntervalSince(start) < 60 { try? await Task.sleep(nanoseconds: 100_000_000) }
            let reply = doc.transcript.turns.last
            say("reply: \(reply?.text ?? reply?.error ?? "none")")
            expect(reply?.role == .assistant && reply?.error == nil, "the reply has no error (\(reply?.error ?? ""))")
            expect(reply?.text.isEmpty == false, "the reply isn't empty")
        }

        server.stop()
        expect(server.state == .stopped, "stopped")
        if pid > 0 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            expect(kill(pid, 0) != 0, "the server process is gone")
        }
        expect(!FileManager.default.fileExists(atPath: server.pidFile.path), "the pid file is removed")
        say(ok ? "passed" : "FAILED")
        return ok
    }
}
