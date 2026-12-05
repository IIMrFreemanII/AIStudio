import Foundation
import Observation

/// Our GPU server (`python -m aistudio_gpu serve --llm-only`) running on this Mac as a child process, on 127.0.0.1.
/// The chat model menu shows it as "This Mac"; models run on llama.cpp and cost nothing.
@MainActor @Observable package final class LocalServer {
    package static let shared = LocalServer()

    package enum State: Equatable {
        case stopped, starting, running(port: Int), failed(String)
    }

    package private(set) var state: State = .stopped

    /// The folder everything of the local server lives in.
    package let root: URL
    package var modelsDir: URL { root.appendingPathComponent("models") }
    package var dataDir: URL { root.appendingPathComponent("data") }
    package var tokenFile: URL { root.appendingPathComponent("token") }
    package var logURL: URL { root.appendingPathComponent("server.log") }
    package var pidFile: URL { root.appendingPathComponent("server.pid") }

    /// Extra environment for the server (the smoke test sets AISTUDIO_FAKE_LLM=1).
    package var extraEnvironment: [String: String] = [:]

    @ObservationIgnored private let environment: [String: String]
    @ObservationIgnored private let llamaRoot: URL
    @ObservationIgnored private var cachedUV: URL??
    @ObservationIgnored private var cachedLlama: URL??
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var stopping = false

    package init(root: URL? = nil, llamaRoot: URL? = nil,
                 environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AIStudio")
        if let root {
            self.root = root
        } else if let p = environment["AISTUDIO_LOCAL_LLM_ROOT"], !p.isEmpty {
            self.root = URL(fileURLWithPath: p)
        } else if ServerConnection.isAutomatedRun {
            self.root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aistudio-local-llm-\(ProcessInfo.processInfo.processIdentifier)")
        } else {
            self.root = support.appendingPathComponent("local-llm")
        }
        self.llamaRoot = llamaRoot ?? support.appendingPathComponent("llama.cpp")
    }

    // MARK: Lookups

    /// The bundled server sources: env AISTUDIO_LOCAL_SERVER_DIR, else the app bundle's `gpu-server`.
    package var serverDir: URL? {
        var candidates: [URL] = []
        if let p = environment["AISTUDIO_LOCAL_SERVER_DIR"], !p.isEmpty { candidates.append(URL(fileURLWithPath: p)) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("gpu-server")) }
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("aistudio_gpu/__main__.py").path)
        }
    }

    /// uv: PATH and the usual install folders (cached; `recheck()` clears).
    package var uvPath: URL? {
        if let c = cachedUV { return c }
        let u = Self.locate("uv", environment: environment)
        cachedUV = .some(u)
        return u
    }

    /// llama-server: env AISTUDIO_LLAMA_SERVER, else the built `current` copy.
    package var llamaServer: URL? {
        if let c = cachedLlama { return c }
        var found: URL?
        if let p = environment["AISTUDIO_LLAMA_SERVER"], !p.isEmpty, FileManager.default.isExecutableFile(atPath: p) {
            found = URL(fileURLWithPath: p)
        } else {
            let p = llamaRoot.appendingPathComponent("current/bin/llama-server")
            if FileManager.default.isExecutableFile(atPath: p.path) { found = p }
        }
        cachedLlama = .some(found)
        return found
    }

    /// The folder name `current` points to (the pinned llama.cpp commit).
    package var llamaCommit: String? {
        let link = llamaRoot.appendingPathComponent("current").path
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return nil }
        let name = (dest as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    package var available: Bool { uvPath != nil && serverDir != nil }

    package var baseURL: URL? {
        if case .running(let p) = state { return URL(string: "http://127.0.0.1:\(p)") }
        return nil
    }

    /// The server's token (it creates the file on start): the first word in it.
    package var token: String? {
        guard let s = try? String(contentsOf: tokenFile, encoding: .utf8) else { return nil }
        return s.split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    package func recheck() {
        cachedUV = nil
        cachedLlama = nil
    }

    package nonisolated static func locate(_ name: String, environment: [String: String]) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["\(home)/.local/bin", "\(home)/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        var seen = Set<String>()
        for dir in dirs where !dir.isEmpty && seen.insert(dir).inserted {
            let path = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// A free TCP port on 127.0.0.1 (bind port 0, read it back, close).
    package nonisolated static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0 else { return nil }
        let port = Int(UInt16(bigEndian: out.sin_port))
        return port > 0 ? port : nil
    }

    // MARK: Lifecycle

    package struct StartError: LocalizedError {
        package let message: String
        package var errorDescription: String? { message }
    }

    package func ensureRunning() async throws -> URL {
        await start()
        if let u = baseURL { return u }
        if case .failed(let m) = state { throw StartError(message: m) }
        throw StartError(message: "The local server isn't running.")
    }

    package func start() async {
        switch state {
        case .running, .starting: return
        default: break
        }
        guard let uv = uvPath else { state = .failed("uv isn't installed."); return }
        guard let dir = serverDir else { state = .failed("The server sources aren't in the app."); return }
        state = .starting
        stopping = false
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } catch {
            state = .failed("Can't create \(root.path): \(error.localizedDescription)"); return
        }
        await killStale()
        guard let port = Self.freePort() else { state = .failed("No free port on 127.0.0.1."); return }

        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        guard let log = try? FileHandle(forWritingTo: logURL) else { state = .failed("Can't open \(logURL.path)."); return }
        _ = try? log.seekToEnd()

        let p = Process()
        p.executableURL = uv
        p.currentDirectoryURL = dir
        p.arguments = ["run", "--quiet", "--no-project", "--with", "fastapi==0.162.2", "--with", "uvicorn==0.54.0",
                       "--with", "websockets", "--with", "httpx==0.28.1", "--with", "numpy", "--with", "pillow",
                       "--with", "opentelemetry-api==1.45.0", "--with", "huggingface_hub",
                       "python", "-m", "aistudio_gpu", "serve", "--llm-only", "--host", "127.0.0.1",
                       "--port", "\(port)", "--models", modelsDir.path, "--data", dataDir.path,
                       "--token-file", tokenFile.path]
        var env = environment
        env["PYTHONUNBUFFERED"] = "1"
        let extra = [uv.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)).joined(separator: ":")
        if let l = llamaServer { env["AISTUDIO_LLAMA_SERVER"] = l.path }
        for (k, v) in extraEnvironment { env[k] = v }
        p.environment = env
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor in self?.processEnded(proc, status: status) }
        }
        do { try p.run() } catch {
            state = .failed("Can't start uv: \(error.localizedDescription)"); return
        }
        process = p
        try? "\(p.processIdentifier)\n".write(to: pidFile, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(180)
        let url = URL(string: "http://127.0.0.1:\(port)")!
        while Date() < deadline {
            if process !== p || !p.isRunning {
                if stopping { return }  // Stop pressed while starting: stop() already set .stopped
                if case .failed = state { return }
                if process === p { process = nil }
                state = .failed("The local server exited: \(logTail())")
                try? fm.removeItem(at: pidFile)
                return
            }
            if let t = token, (try? await GPUJobClient(baseURL: url, token: t).info()) != nil {
                state = .running(port: port)
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        stop()
        state = .failed("The local server didn't answer within 3 minutes: \(logTail())")
    }

    package func stop() {
        stopping = true
        if let p = process {
            Self.terminate(pid: p.processIdentifier, within: 10)
            process = nil
        }
        try? FileManager.default.removeItem(at: pidFile)
        state = .stopped
    }

    package func restart() async {
        stop()
        await start()
    }

    private func processEnded(_ proc: Process, status: Int32) {
        guard process === proc, !stopping else { return }
        process = nil
        try? FileManager.default.removeItem(at: pidFile)
        if case .running = state { state = .failed("The local server stopped: \(logTail())") }
        // While starting, the readiness loop reports the exit.
    }

    // MARK: Helpers

    private func logTail(lines: Int = 5) -> String {
        guard let s = try? String(contentsOf: logURL, encoding: .utf8) else { return "" }
        return s.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).joined(separator: "\n")
    }

    /// A server left behind by an earlier run (pid file, still alive, and really ours): stopped.
    private func killStale() async {
        guard let s = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, kill(pid, 0) == 0 else {
            try? FileManager.default.removeItem(at: pidFile); return
        }
        if Self.commandLine(pid: pid).contains("aistudio_gpu serve") {
            await Task.detached { Self.terminate(pid: pid, within: 5) }.value
        }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private nonisolated static func commandLine(pid: Int32) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", "\(pid)", "-o", "command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// SIGTERM, wait up to `seconds`, then SIGKILL.
    private nonisolated static func terminate(pid: Int32, within seconds: Double) {
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return }
            // A child of ours that has exited is a zombie until reaped; waitpid reaps it.
            var st: Int32 = 0
            if waitpid(pid, &st, WNOHANG) == pid { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        kill(pid, SIGKILL)
        var st: Int32 = 0
        _ = waitpid(pid, &st, 0)
    }
}
