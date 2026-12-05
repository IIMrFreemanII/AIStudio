import AIStudioAppCore
import ChatKit
import Foundation
import LLMClient
import NodesRemote

extension SmokeTest {
    /// A tiny valid GGUF file: one F32 tensor of 64×8 zeros, a llama header with just the keys the server reads.
    static func tinyGGUF() -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func str(_ s: String) { u64(UInt64(s.utf8.count)); d.append(contentsOf: Array(s.utf8)) }
        func kvString(_ k: String, _ v: String) { str(k); u32(8); str(v) }
        func kvU32(_ k: String, _ v: UInt32) { str(k); u32(4); u32(v) }
        d.append(contentsOf: Array("GGUF".utf8))
        u32(3); u64(1); u64(7)
        kvString("general.architecture", "llama")
        kvString("general.name", "Smoke GGUF")
        kvU32("llama.block_count", 2)
        kvU32("llama.context_length", 4096)
        kvU32("llama.embedding_length", 64)
        kvU32("llama.attention.head_count", 4)
        kvU32("llama.attention.head_count_kv", 4)
        str("token_embd.weight"); u32(2); u64(64); u64(8); u32(0); u64(0)
        while d.count % 32 != 0 { d.append(0) }
        d.append(Data(count: 64 * 8 * 4))
        return d
    }

    /// `--smoke-mac-copy`: "Make Mac Copy…" end to end with two local servers and no money: a second server "Remote"
    /// holds a tiny GGUF model (so the copy is `asIs`: no conversion), the app downloads it (resuming a pre-made
    /// `.part` file), installs it on This Mac, and a chat turn runs on the copy.
    static func runMacCopy(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-mac-copy] \(s)"); fflush(stdout) }
        var ok = true
        func expect(_ c: Bool, _ what: String) { if !c { say("FAIL: \(what)"); ok = false } }
        let fm = FileManager.default
        let local = LocalServer.shared
        let llm = model.llm
        guard local.available, let uv = local.uvPath, let serverDir = local.serverDir else {
            say("FAIL: uv or the server sources are missing"); return false
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent("smoke-mac-copy-\(UUID().uuidString.prefix(8))")
        let remoteDir = tmp.appendingPathComponent("remote")
        try? fm.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        var remote: Process?
        defer {
            if let p = remote, p.isRunning {
                kill(p.processIdentifier, SIGTERM)
                let end = Date().addingTimeInterval(10)
                while p.isRunning, Date() < end { Thread.sleep(forTimeInterval: 0.1) }
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            local.stop()
            try? fm.removeItem(at: tmp)
            if local.root.lastPathComponent.hasPrefix("aistudio-local-llm-") { try? fm.removeItem(at: local.root) }
        }

        // 1. The second server, "Remote".
        guard let port = LocalServer.freePort() else { say("FAIL: no free port"); return false }
        let tokenFile = remoteDir.appendingPathComponent("token")
        try? "smoke-remote-token\n".write(to: tokenFile, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = uv
        p.currentDirectoryURL = serverDir
        p.arguments = ["run", "--quiet", "--no-project", "--with", "fastapi==0.162.2", "--with", "uvicorn==0.54.0",
                       "--with", "websockets", "--with", "httpx==0.28.1", "--with", "numpy", "--with", "pillow",
                       "--with", "opentelemetry-api==1.45.0", "--with", "huggingface_hub",
                       "python", "-m", "aistudio_gpu", "serve", "--llm-only", "--host", "127.0.0.1", "--port", "\(port)",
                       "--models", remoteDir.appendingPathComponent("models").path,
                       "--data", remoteDir.appendingPathComponent("data").path, "--token-file", tokenFile.path]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["AISTUDIO_FAKE_LLM"] = "1"
        env["PATH"] = ([uv.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
            + (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)).joined(separator: ":")
        p.environment = env
        let log = remoteDir.appendingPathComponent("server.log")
        fm.createFile(atPath: log.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: log)
        p.standardOutput = logHandle
        p.standardError = logHandle
        do { try p.run() } catch { say("FAIL: can't start the remote server: \(error.localizedDescription)"); return false }
        remote = p
        let base = "http://127.0.0.1:\(port)"
        let up = Date().addingTimeInterval(120)
        var ready = false
        while Date() < up, p.isRunning {
            if (try? await GPUJobClient(baseURL: URL(string: base)!, token: "smoke-remote-token").info()) != nil { ready = true; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard ready else {
            say("FAIL: the remote server didn't come up: \((try? String(contentsOf: log, encoding: .utf8))?.suffix(400) ?? "")")
            return false
        }
        say("remote server on port \(port)")
        let conn = ServerConnection(name: "Smoke Remote", kind: .gpu, baseURL: base)
        model.connections.save(conn, token: "smoke-remote-token")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("FAIL: remote not online"); return false }
        guard let remoteClient = llm.client(conn.id) else { say("FAIL: no client for the remote"); return false }

        // 2. A tiny GGUF model on Remote.
        let gguf = tinyGGUF()
        let source = tmp.appendingPathComponent("smoke-tiny.gguf")
        try? gguf.write(to: source)
        let mid = "smoke-gguf"
        do {
            _ = try await remoteClient.install(LLMInstallRequest(url: GGUFLink.make(model: source, mmproj: nil), id: mid, name: "Smoke GGUF"))
        } catch { say("FAIL: install on the remote: \(error.localizedDescription)"); return false }
        let key = LLMKey(serverID: conn.id, modelID: mid)
        let installed = Date().addingTimeInterval(60)
        while Date() < installed {
            await llm.refresh(conn.id)
            if llm.model(key)?.installed == true { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        expect(llm.model(key)?.installed == true, "the GGUF is installed on the remote (\(llm.listings[conn.id]?.installs[mid]?.error ?? "no error"))")
        guard llm.model(key)?.installed == true else { return false }

        // 3. This Mac.
        local.extraEnvironment = ["AISTUDIO_FAKE_LLM": "1"]
        do { _ = try await local.ensureRunning() } catch { say("FAIL: This Mac's server didn't start: \(error.localizedDescription)"); return false }
        await llm.refresh(LocalMacSource.serverID)
        expect(llm.errors[LocalMacSource.serverID] == nil, "This Mac listing: \(llm.errors[LocalMacSource.serverID] ?? "")")

        // The resume check: a .part file with the first 100 bytes where the download goes.
        var fileName = ""
        if let st = try? await remoteClient.ggufState(mid) {
            expect(st.state == "done" && st.files?.count == 1, "a GGUF model's copy is done at once (\(st.state), \(st.files?.count ?? -1) files)")
            fileName = st.files?.first?.name ?? ""
            if let f = st.files?.first { expect(f.size == Int64(gguf.count), "the listed size is the file's (\(f.size) vs \(gguf.count))") }
        } else { expect(false, "ggufState failed") }
        let downloads = local.root.appendingPathComponent("downloads").appendingPathComponent(mid)
        try? fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try? gguf.prefix(100).write(to: downloads.appendingPathComponent(fileName + ".part"))

        // 4. Offer, run, wait.
        guard let offer = await llm.macCopies.offer(key) else {
            say("FAIL: no offer (\(llm.macCopies.lastError ?? "no error"))"); return false
        }
        say("offer: \(offer.title); usd \(offer.usd); notes \(offer.notes)")
        expect(offer.usd == 0, "an as-is copy is free")
        offer.run()
        var phases: [String] = []
        let deadline = Date().addingTimeInterval(60)
        var finished = false
        while Date() < deadline {
            if let job = llm.macCopies.jobs[key] {
                let name: String
                switch job.phase {
                case .converting: name = "converting"
                case .downloading(let d, let t): name = "downloading \(d)/\(t)"
                case .installing: name = "installing"
                case .done: name = "done"; finished = true
                case .failed(let e): name = "failed: \(e)"; finished = true
                }
                if phases.last != name { phases.append(name); say("phase: \(name)") }
                if finished { break }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        expect(finished && phases.last == "done", "the job finished as done (\(phases.last ?? "no phase"))")
        guard phases.last == "done" else { return false }

        // 5. The copy is on This Mac, byte for byte, and chats.
        let macID = MacCopies.macID(key)
        await llm.refresh(LocalMacSource.serverID)
        let copy = llm.model(LLMKey(serverID: LocalMacSource.serverID, modelID: macID))
        expect(copy?.installed == true, "\(macID) is installed on This Mac")
        say("This Mac has \(copy?.name ?? "nothing") (\(copy?.gpuLabel ?? "?"))")
        var identical = false
        if let walker = fm.enumerator(at: local.modelsDir, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where url.pathExtension == "gguf" {
                if (try? Data(contentsOf: url)) == gguf { identical = true }
            }
        }
        expect(identical, "an installed GGUF equals the source byte for byte (the resumed download)")
        expect(!fm.fileExists(atPath: downloads.path), "the downloads folder is cleaned up")

        let macKey = LLMKey(serverID: LocalMacSource.serverID, modelID: macID)
        let doc = model.chatsModel.newChat(model: macKey)
        doc.draft = "hello there"
        model.chatsModel.send(doc)
        let start = Date()
        while doc.isStreaming, Date().timeIntervalSince(start) < 60 { try? await Task.sleep(nanoseconds: 100_000_000) }
        let reply = doc.transcript.turns.last
        say("reply: \(reply?.text ?? reply?.error ?? "none")")
        expect(reply?.role == .assistant && reply?.error == nil && reply?.text.isEmpty == false, "a chat turn on the copy works (\(reply?.error ?? ""))")

        // 6. Stop both; nothing of ours is left.
        let remotePID = p.processIdentifier
        kill(remotePID, SIGTERM)
        let end = Date().addingTimeInterval(10)
        while p.isRunning, Date() < end { try? await Task.sleep(nanoseconds: 100_000_000) }
        expect(!p.isRunning, "the remote server stopped")
        local.stop()
        expect(local.state == .stopped, "This Mac's server stopped")
        say(ok ? "passed" : "FAILED")
        return ok
    }
}
