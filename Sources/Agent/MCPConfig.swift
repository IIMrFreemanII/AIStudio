import CryptoKit
import Foundation

/// One MCP server from a `mcp.json` / `.mcp.json` file (Claude Code's format).
public struct MCPServerConfig: Equatable, Sendable {
    public enum Scope: String, Sendable { case app, project }
    public enum Transport: Equatable, Sendable {
        case stdio(command: String, args: [String], env: [String: String], cwd: String?)
        case http(url: String, headers: [String: String])
    }
    public var name: String
    public var scope: Scope
    public var transport: Transport
    /// Seconds per tool call (the entry's "timeout"; nil: 300).
    public var timeout: Double?
    /// Name + scope + the entry's canonical JSON: a changed entry is a new connection.
    public var key: String

    public init(name: String, scope: Scope, transport: Transport, timeout: Double? = nil, key: String? = nil) {
        self.name = name
        self.scope = scope
        self.transport = transport
        self.timeout = timeout
        self.key = key ?? "\(name)|\(scope.rawValue)"
    }
}

public enum MCPConfig {
    /// ~/Library/Application Support/AIStudio/mcp.json: the servers for every agent chat.
    public static var appFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIStudio/mcp.json")
    }

    /// `<root>/.mcp.json`: a project's servers, for its coding chats once the user trusts the file.
    public static func projectFile(_ root: URL) -> URL { root.appendingPathComponent(".mcp.json") }

    /// {"mcpServers": {name: {...}}}. An entry with "command" is stdio (args, env, cwd); one with "url" is HTTP
    /// (headers; "type" "http"/"streamable-http" or absent). "type": "sse" is an error; "disabled": true entries are
    /// skipped. Bad JSON → errors["(file)"].
    public static func parse(_ data: Data, scope: MCPServerConfig.Scope) -> (servers: [MCPServerConfig], errors: [String: String]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], ["(file)": "not a JSON object"])
        }
        guard let entries = root["mcpServers"] as? [String: Any] else { return ([], [:]) }
        var servers: [MCPServerConfig] = []
        var errors: [String: String] = [:]
        for name in entries.keys.sorted() {
            guard let e = entries[name] as? [String: Any] else { errors[name] = "the entry isn't an object"; continue }
            if (e["disabled"] as? Bool) == true { continue }
            let type = (e["type"] as? String)?.lowercased()
            if type == "sse" { errors[name] = "SSE servers aren't supported; use streamable HTTP"; continue }
            let canon = (try? JSONSerialization.data(withJSONObject: e, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let key = "\(name)|\(scope.rawValue)|\(canon)"
            let timeout = (e["timeout"] as? Double).flatMap { $0 > 0 ? $0 : nil }
            if let command = e["command"] as? String, !command.isEmpty, type == nil || type == "stdio" {
                let args = (e["args"] as? [Any])?.map { "\($0)" } ?? []
                let env = (e["env"] as? [String: Any])?.mapValues { "\($0)" } ?? [:]
                servers.append(MCPServerConfig(name: name, scope: scope,
                                               transport: .stdio(command: command, args: args, env: env, cwd: e["cwd"] as? String),
                                               timeout: timeout, key: key))
            } else if let url = e["url"] as? String, !url.isEmpty, type == nil || type == "http" || type == "streamable-http" {
                let headers = (e["headers"] as? [String: Any])?.mapValues { "\($0)" } ?? [:]
                servers.append(MCPServerConfig(name: name, scope: scope, transport: .http(url: url, headers: headers),
                                               timeout: timeout, key: key))
            } else if let type, type != "stdio", type != "http", type != "streamable-http" {
                errors[name] = "unknown server type \"\(type)\""
            } else {
                errors[name] = "needs a \"command\" (stdio) or a \"url\" (HTTP)"
            }
        }
        return (servers, errors)
    }

    /// The file's servers; a missing file has none.
    public static func load(_ url: URL, scope: MCPServerConfig.Scope) -> (servers: [MCPServerConfig], errors: [String: String]) {
        guard let data = try? Data(contentsOf: url) else { return ([], [:]) }
        return parse(data, scope: scope)
    }

    /// ${VAR} and ${VAR:-default} from `env`; an unknown VAR is "".
    public static func expand(_ s: String, env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "$", s.index(after: i) < s.endIndex, s[s.index(after: i)] == "{",
               let close = s[i...].firstIndex(of: "}") {
                let body = s[s.index(i, offsetBy: 2)..<close]
                if let r = body.range(of: ":-") {
                    let name = String(body[..<r.lowerBound]), fallback = String(body[r.upperBound...])
                    if let v = env[name], !v.isEmpty { out += v } else { out += fallback }
                } else {
                    out += env[String(body)] ?? ""
                }
                i = s.index(after: close)
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }
}

/// Project servers run only after the user trusts that exact `.mcp.json` (its path and the SHA-256 of its bytes).
public struct MCPTrust {
    let defaults: UserDefaults
    static let key = "mcpTrustedProjects"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func hash(_ root: URL) -> String? {
        guard let data = try? Data(contentsOf: MCPConfig.projectFile(root)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func path(_ root: URL) -> String { root.standardizedFileURL.path }

    /// True when the project has no `.mcp.json`, or the user trusted its current contents.
    public func isTrusted(_ root: URL) -> Bool {
        guard let h = hash(root) else { return true }
        return (defaults.dictionary(forKey: Self.key) as? [String: String])?[path(root)] == h
    }

    public func trust(_ root: URL) {
        guard let h = hash(root) else { return }
        var d = (defaults.dictionary(forKey: Self.key) as? [String: String]) ?? [:]
        d[path(root)] = h
        defaults.set(d, forKey: Self.key)
    }

    public func revoke(_ root: URL) {
        var d = (defaults.dictionary(forKey: Self.key) as? [String: String]) ?? [:]
        d[path(root)] = nil
        defaults.set(d, forKey: Self.key)
    }
}
