import Foundation

/// Finding the `claude` binary and building the environment and arguments it runs with.
enum ClaudeCLI {
    /// The first executable `claude` on PATH or in the usual install folders (an app opened from Finder gets a short
    /// PATH, so the folders are listed too).
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["\(home)/.local/bin", "\(home)/.claude/local", "\(home)/.volta/bin", "/opt/homebrew/bin", "/usr/local/bin",
                 "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/bin"]
        var seen = Set<String>()
        for dir in dirs where !dir.isEmpty && seen.insert(dir).inserted {
            let path = (dir as NSString).appendingPathComponent("claude")
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// The process environment: a clean one (nothing of a Claude Code session the app may have been started from),
    /// with the config folder, the token and long MCP timeouts (a tool may wait for the user for a long time).
    static func environment(binary: URL, launch: ClaudeLaunch, token: String,
                            base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var path = [binary.deletingLastPathComponent().path, "\(home)/.local/bin", "\(home)/.volta/bin", "/opt/homebrew/bin",
                    "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        if let p = base["PATH"] { path += p.split(separator: ":").map(String.init) }
        var seen = Set<String>()
        path = path.filter { seen.insert($0).inserted }
        var env: [String: String] = [
            "HOME": home,
            "PATH": path.joined(separator: ":"),
            "LANG": base["LANG"] ?? "en_US.UTF-8",
            "TMPDIR": base["TMPDIR"] ?? NSTemporaryDirectory(),
            "CLAUDE_CONFIG_DIR": launch.configDir.path,
            "CLAUDE_CODE_OAUTH_TOKEN": token,
            "MCP_TOOL_TIMEOUT": "86400000",
            "MCP_TIMEOUT": "30000",
            "DISABLE_AUTOUPDATER": "1",
            "DISABLE_TELEMETRY": "1",
            "DISABLE_ERROR_REPORTING": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
        ]
        for key in ["USER", "LOGNAME", "SHELL", "VOLTA_HOME", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy",
                    "http_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS"] {
            if let v = base[key] { env[key] = v }
        }
        if env["VOLTA_HOME"] == nil, FileManager.default.fileExists(atPath: "\(home)/.volta") { env["VOLTA_HOME"] = "\(home)/.volta" }
        return env
    }

    /// The `--effort` value for a request's reasoning effort (nil: the CLI's default).
    static func effort(_ requested: String?) -> String? {
        guard let r = requested?.lowercased() else { return nil }
        if ClaudeSource.efforts.contains(r) { return r }
        if r == "off" || r == "minimal" || r == "none" { return "low" }
        return nil
    }

    /// Arguments for a session's process.
    static func arguments(model: String, effort: String?, systemPromptFile: URL, mcpConfig: String?,
                          sessionID: String, resume: Bool, persist: Bool) -> [String] {
        var a = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                 "--include-partial-messages", "--model", model, "--tools", "", "--strict-mcp-config",
                 "--setting-sources", "", "--system-prompt-file", systemPromptFile.path]
        if let effort { a += ["--effort", effort] }
        if let mcpConfig { a += ["--mcp-config", mcpConfig, "--allowedTools", "mcp__aistudio"] }
        if persist {
            a += resume ? ["--resume", sessionID] : ["--session-id", sessionID]
        } else {
            a += ["--no-session-persistence"]
        }
        return a
    }

    /// The version `<binary> --version` prints ("2.1.337" from "2.1.337 (Claude Code)"), or nil when it can't be read
    /// in 15 s. Runs a process: not on the main thread.
    static func readVersion(_ binary: URL, launch: ClaudeLaunch) -> String? {
        let p = Process()
        p.executableURL = binary
        p.arguments = ["--version"]
        p.environment = environment(binary: binary, launch: launch, token: "")
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        let first = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first
        let word = first?.split(separator: " ").first.map(String.init)
        return word.flatMap { versionParts($0) != nil ? $0 : nil }
    }

    /// "2.1.337" → [2, 1, 337]; nil when it isn't a dotted version.
    static func versionParts(_ v: String) -> [Int]? {
        let parts = v.split(separator: ".").map { Int($0) }
        guard parts.count >= 2, !parts.contains(where: { $0 == nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    /// Whether version `a` is older than `b` (both dotted; an unreadable one counts as not older).
    static func isOlder(_ a: String, than b: String) -> Bool {
        guard let x = versionParts(a), let y = versionParts(b) else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    /// The CLI's own refusal of an old version: "Claude Code 2.1.261 does not support this model; version 2.1.280 or
    /// newer is required. …" → (found, needed).
    static func outdatedVersions(in text: String) -> (found: String, needed: String)? {
        guard text.lowercased().contains("or newer is required") else { return nil }
        func word(after marker: String) -> String? {
            guard let r = text.range(of: marker) else { return nil }
            let w = text[r.upperBound...].split(separator: " ").first.map(String.init)?
                .trimmingCharacters(in: CharacterSet(charactersIn: ";,.").union(.whitespaces))
            return w.flatMap { versionParts($0) != nil ? $0 : nil }
        }
        guard let needed = word(after: "version ") else { return nil }
        return (word(after: "Claude Code ") ?? "?", needed)
    }

    /// The `--mcp-config` JSON pointing the CLI at a session's route on the app's MCP server.
    static func mcpConfig(port: UInt16, key: String, secret: String) -> String {
        let server: [String: Any] = ["type": "http", "url": "http://127.0.0.1:\(port)/mcp/\(key)",
                                     "headers": ["Authorization": "Bearer \(secret)"]]
        let data = (try? JSONSerialization.data(withJSONObject: ["mcpServers": ["aistudio": server]],
                                                options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
