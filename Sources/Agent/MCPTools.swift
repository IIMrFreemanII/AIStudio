import CryptoKit
import Foundation
import LLMClient

/// Connections to MCP servers, shared by every chat; their tools as `AgentTool`s.
public actor MCPHub {
    public enum Status: Equatable, Sendable { case starting, connected(tools: Int), failed(String) }

    private struct Entry {
        var client: MCPClient
        var tools: [MCPToolInfo]
        var instructions: String?
    }

    public private(set) var status: [String: Status] = [:]
    private var entries: [String: Entry] = [:]
    private var connecting: [String: Task<Entry, Error>] = [:]
    private var known: [String: (config: MCPServerConfig, root: URL?)] = [:]

    public init() {}

    /// Connects (or reuses) each server, at most `timeout` seconds each, all at once; returns their tools as AgentTools
    /// and one deferred group per server. Servers that fail are left out and keep a `.failed` status.
    public func tools(for servers: [MCPServerConfig], root: URL?, timeout: Double = 20) async -> (tools: [any AgentTool], groups: [ToolGroup]) {
        for s in servers { known[s.key] = (s, root) }
        let results: [(MCPServerConfig, Entry?)] = await withTaskGroup(of: (Int, Entry?).self) { group in
            for (i, s) in servers.enumerated() {
                group.addTask { (i, await self.entry(for: s, root: root, timeout: timeout)) }
            }
            var out: [Int: Entry] = [:]
            for await (i, e) in group { if let e { out[i] = e } }
            return servers.enumerated().map { ($1, out[$0]) }
        }
        var tools: [any AgentTool] = []
        var groups: [ToolGroup] = []
        for (config, entry) in results {
            guard let entry else { continue }
            let mine = entry.tools.map { MCPTool(server: config, info: $0, client: entry.client) }
            tools += mine
            let first = entry.instructions?.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let summary = first.isEmpty ? "tools from the MCP server \(config.name)" : String(first.prefix(100))
            groups.append(ToolGroup(name: "mcp_\(MCPTool.sanitize(config.name))", summary: summary, tools: mine.map(\.name)))
        }
        return (tools, groups)
    }

    private func entry(for config: MCPServerConfig, root: URL?, timeout: Double) async -> Entry? {
        if let e = entries[config.key] {
            if await e.client.isAlive {
                if await e.client.takeStale() {
                    if let tools = try? await e.client.listTools() {
                        var n = e
                        n.tools = tools
                        entries[config.key] = n
                        status[config.key] = .connected(tools: tools.count)
                        return n
                    }
                } else {
                    return e
                }
            }
            entries[config.key] = nil
            await e.client.stop()
        }
        let task: Task<Entry, Error>
        if let t = connecting[config.key] {
            task = t
        } else {
            status[config.key] = .starting
            task = Task { try await Self.connect(config, root: root, timeout: timeout) }
            connecting[config.key] = task
        }
        do {
            let e = try await task.value
            connecting[config.key] = nil
            if entries[config.key] == nil { entries[config.key] = e }
            status[config.key] = .connected(tools: e.tools.count)
            return entries[config.key]
        } catch {
            connecting[config.key] = nil
            status[config.key] = .failed(error.localizedDescription)
            return nil
        }
    }

    private static func connect(_ config: MCPServerConfig, root: URL?, timeout: Double) async throws -> Entry {
        let client = MCPClient(config: config, root: root)
        do {
            let tools: [MCPToolInfo] = try await mcpDeadline(timeout, error: .timeout("connecting")) {
                try await client.start()
                return try await client.listTools()
            }
            return Entry(client: client, tools: tools, instructions: await client.instructions)
        } catch {
            await client.stop()
            throw error
        }
    }

    /// Drops the connection and connects again (the next `tools(for:)` call finds it ready).
    public func reconnect(_ key: String) async {
        guard let k = known[key] else { return }
        if let e = entries.removeValue(forKey: key) { await e.client.stop() }
        _ = await entry(for: k.config, root: k.root, timeout: 20)
    }

    /// Stops every server.
    public func shutdown() async {
        let all = Array(entries.values)
        entries = [:]
        for t in connecting.values { t.cancel() }
        connecting = [:]
        for e in all { await e.client.stop() }
        status = [:]
    }
}

/// One tool of an MCP server.
public struct MCPTool: AgentTool {
    let server: MCPServerConfig
    let info: MCPToolInfo
    let client: MCPClient

    public init(server: MCPServerConfig, info: MCPToolInfo, client: MCPClient) {
        self.server = server
        self.info = info
        self.client = client
    }

    public var name: String { Self.mcpName(server.name, info.name) }
    public var description: String { info.description.isEmpty ? "Tool \(info.name) from MCP server \(server.name)." : info.description }
    public var parameters: JSONValue {
        if case .object(let o) = info.inputSchema, o["type"]?.string == "object" { return info.inputSchema }
        return .object(["type": .string("object"), "properties": .object([:])])
    }
    public var effect: ToolEffect { .execute }

    static func sanitize(_ s: String) -> String {
        String(s.unicodeScalars.map { c in
            (c.isASCII && (CharacterSet.alphanumerics.contains(c) || c == "_" || c == "-")) ? Character(c) : "_"
        })
    }

    /// `mcp__<server>__<tool>`, 64 characters at most (a long one is cut and ends with a hash of the full name).
    public static func mcpName(_ server: String, _ tool: String) -> String {
        let full = "mcp__\(sanitize(server))__\(sanitize(tool))"
        guard full.count > 64 else { return full }
        let hash = SHA256.hash(data: Data(full.utf8)).map { String(format: "%02x", $0) }.joined().prefix(6)
        return String(full.prefix(64 - 7)) + "_" + hash
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        var detail: String?
        if !args.raw.isEmpty, let d = try? JSONSerialization.data(withJSONObject: args.raw, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            detail = String(decoding: d, as: UTF8.self)
        }
        return ToolPreview(kind: .run, title: "\(server.name): \(info.name)", detail: detail, command: name)
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let data = try JSONSerialization.data(withJSONObject: args.raw)
        let arguments = try JSONDecoder().decode(JSONValue.self, from: data)
        do {
            let r = try await client.call(info.name, arguments: arguments, timeout: server.timeout ?? 300)
            return ToolOutput(clip(r.text, max: 30_000), isError: r.isError, images: r.images)
        } catch {
            return ToolOutput(error.localizedDescription, isError: true)
        }
    }
}
