import Agent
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

    /// `--smoke-local-real <model.gguf> [--mmproj <file>] [--image <png>]`: the same path with the REAL engine: installs the
    /// GGUF from a file:// link, then plain chat, thinking, a tool call, a picture (with a projector), stop, and checks no
    /// llama-server is left.
    static func runLocalReal(_ model: AppModel, gguf: String) async -> Bool {
        func say(_ s: String) { print("[smoke-local-real] \(s)"); fflush(stdout) }
        var ok = true
        func expect(_ c: Bool, _ what: String) { if !c { say("FAIL: \(what)"); ok = false } }
        var summary: [String] = []
        func step(_ n: String, _ seconds: Double, _ passed: Bool) {
            summary.append(String(format: "%@: %@ (%.1f s)", n, passed ? "passed" : "FAILED", seconds))
        }
        let server = LocalServer.shared
        let llm = model.llm
        let fm = FileManager.default
        defer {
            // Only ever delete a temp root of an automated run, never the user's real one.
            if server.root.lastPathComponent.hasPrefix("aistudio-local-llm-") { try? fm.removeItem(at: server.root) }
        }
        guard server.available else { say("FAIL: uv or the server sources are missing"); return false }
        guard server.llamaServer != nil else { say("FAIL: no llama-server found (AISTUDIO_LLAMA_SERVER or the built llama.cpp copy)"); return false }
        let modelURL = URL(fileURLWithPath: gguf)
        guard fm.fileExists(atPath: gguf) else { say("FAIL: no such file \(gguf)"); return false }
        let projURL = SmokeTest.argument("--mmproj").map { URL(fileURLWithPath: $0) } ?? GGUFLink.siblingProjector(of: modelURL)
        let imagePath = SmokeTest.argument("--image") ?? "design/icon/AppIcon-1024.png"
        say("model \(modelURL.lastPathComponent), projector \(projURL?.lastPathComponent ?? "none")")

        // 1. Server and install.
        var t0 = Date()
        do { _ = try await server.ensureRunning() } catch { say("FAIL: the server didn't start: \(error.localizedDescription)"); return false }
        let id = LocalMacSource.serverID
        await llm.refresh(id)
        guard let client = llm.client(id) else { say("FAIL: no client for This Mac"); return false }
        let mid = "smoke-local"
        let key = LLMKey(serverID: id, modelID: mid)
        do {
            _ = try await client.install(LLMInstallRequest(url: GGUFLink.make(model: modelURL, mmproj: projURL), id: mid, context: 16384))
        } catch { say("FAIL: install: \(error.localizedDescription)"); return false }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            await llm.refresh(id)
            if llm.model(key)?.installed == true { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let listed = llm.model(key)
        expect(listed?.installed == true, "installed within 60 s (\(llm.listings[id]?.installs[mid]?.error ?? "no error"))")
        expect(listed?.gpuLabel == "This Mac", "gpu label is This Mac (\(listed?.gpuLabel ?? "none"))")
        say("installed: \(listed?.name ?? "?"), \(listed?.gpuLabel ?? "?"), context \(listed?.context ?? 0), vision \(listed?.vision ?? false), efforts \(listed?.efforts ?? [])")
        step("install", Date().timeIntervalSince(t0), listed?.installed == true)
        guard listed?.installed == true else { say("FAILED"); server.stop(); return false }
        let efforts = listed?.efforts ?? []

        func run(_ request: ChatRequest) async -> (ReplyAccumulator, TimeInterval?, TimeInterval, String?) {
            var acc = ReplyAccumulator()
            let start = Date()
            var failure: String?
            do { for try await e in client.chat.stream(request) { acc.add(e) } } catch { failure = error.localizedDescription }
            acc.finish()
            return (acc, acc.firstToken.map { $0.timeIntervalSince(start) }, Date().timeIntervalSince(start), failure)
        }
        let question = "What is 17*23? Answer with just the number."

        // 2. Plain chat, thinking off.
        t0 = Date()
        var req = ChatRequest(model: mid, messages: [.user(question)])
        req.maxTokens = 2000
        if efforts.contains("off") { req.reasoningEffort = "off" }
        var (acc, ttft, total, failure) = await run(req)
        var passed = failure == nil && acc.content.contains("391")
        say(String(format: "plain: %@ (first token %.1f s, total %.1f s) %@", acc.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80) as CVarArg,
                   ttft ?? -1, total, failure ?? ""))
        expect(passed, "plain reply contains 391")
        step("plain chat", total, passed)

        // 3. Thinking at the model's top effort.
        let top = efforts.contains("high") ? "high" : efforts.last { $0 != "off" }
        t0 = Date()
        req = ChatRequest(model: mid, messages: [.user(question)])
        req.maxTokens = 6000
        req.reasoningEffort = top
        (acc, ttft, total, failure) = await run(req)
        passed = failure == nil && acc.content.contains("391") && !acc.reasoning.isEmpty
        say(String(format: "thinking (%@): %@ (reasoning %d chars, first token %.1f s, total %.1f s) %@", top ?? "none",
                   acc.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80) as CVarArg, acc.reasoning.count, ttft ?? -1, total, failure ?? ""))
        expect(failure == nil, "thinking request failed: \(failure ?? "")")
        expect(acc.content.contains("391"), "thinking reply contains 391")
        expect(!acc.reasoning.isEmpty, "thinking produced reasoning")
        step("thinking", total, passed)

        // 4. A tool call.
        req = ChatRequest(model: mid, messages: [.user("What's the weather in Kyiv?")])
        req.maxTokens = 2000
        if efforts.contains("off") { req.reasoningEffort = "off" }
        req.tools = [ToolSpec(name: "get_weather", description: "Get the current weather for a city.",
                              parameters: .object(["type": .string("object"),
                                                   "properties": .object(["city": .object(["type": .string("string"), "description": .string("The city name")])]),
                                                   "required": .array([.string("city")])]))]
        (acc, ttft, total, failure) = await run(req)
        let call = acc.tools.calls.first
        passed = failure == nil && call?.name == "get_weather" && call?.arguments.lowercased().contains("kyiv") == true
        say(String(format: "tool call: %@(%@) (total %.1f s) %@", call?.name ?? "none", call?.arguments ?? "", total, failure ?? ""))
        expect(passed, "a get_weather call for Kyiv")
        step("tool call", total, passed)

        // 5. A picture, with a projector.
        if projURL != nil {
            if let data = fm.contents(atPath: imagePath) {
                req = ChatRequest(model: mid, messages: [ChatMessage(role: .user, parts: [
                    .image(url: "data:image/png;base64," + data.base64EncodedString()),
                    .text("What colours are the robot's ears?")])])
                req.maxTokens = 2000
                if efforts.contains("off") { req.reasoningEffort = "off" }
                (acc, ttft, total, failure) = await run(req)
                let low = acc.content.lowercased()
                passed = failure == nil && low.contains("orange") && low.contains("blue")
                say(String(format: "image: %@ (total %.1f s) %@", acc.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160) as CVarArg, total, failure ?? ""))
                expect(passed, "the reply mentions orange and blue")
                step("image", total, passed)
            } else {
                expect(false, "can't read the image \(imagePath) (run from the repo root or pass --image)")
                step("image", 0, false)
            }
        } else { say("no projector: image step skipped") }

        // 6. Stop; no llama-server of ours left.
        t0 = Date()
        await llm.stop(key)
        var cold = false
        let stopDeadline = Date().addingTimeInterval(30)
        while Date() < stopDeadline {
            if let st = try? await client.status(mid), st.state == "cold" { cold = true; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        expect(cold, "status is cold within 30 s of stop")
        server.stop()
        try? await Task.sleep(nanoseconds: 500_000_000)
        let ps = await ShellRunner().run("/bin/ps -ax -o command=", cwd: fm.temporaryDirectory)
        let llamaPath = server.llamaServer?.path ?? "llama-server"
        let left = ps.output.split(separator: "\n").filter { $0.hasPrefix(llamaPath) && $0.contains("--alias smoke-local") }
        expect(left.isEmpty, "a process with our model is still running: \(left.first.map(String.init) ?? "")")
        step("stop", Date().timeIntervalSince(t0), cold && left.isEmpty)

        for line in summary { say(line) }
        say(ok ? "passed" : "FAILED")
        return ok
    }
}
