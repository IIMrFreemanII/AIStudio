import Foundation
import LLMClient

/// A set of deferred tools that go together ("ui", "sessions"), listed in the system prompt by name.
public struct ToolGroup: Sendable, Equatable {
    public var name: String
    /// One line: "drive other Mac apps".
    public var summary: String
    /// The tool names in the group.
    public var tools: [String]
    public init(name: String, summary: String, tools: [String]) {
        self.name = name
        self.summary = summary
        self.tools = tools
    }
}

/// Deferred tools: rarely used tools are sent as tiny stubs, and `tool_search` returns their full schemas.
public enum ToolDeferral {
    /// The stub sent in place of a deferred tool's spec: its first sentence and an open schema.
    public static func stub(_ spec: ToolSpec) -> ToolSpec {
        let line = spec.description.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        var first = line
        if let r = line.range(of: ". ") { first = String(line[..<r.lowerBound]) + "." }
        first = first.trimmingCharacters(in: .whitespaces)
        if first.count > 120 { first = String(first.prefix(119)) + "…" }
        let text = first + " [Deferred: call tool_search with \"select:\(spec.name)\" to see what its parameters mean.]"
        return ToolSpec(name: spec.name, description: text, parameters: slimSchema(spec.parameters))
    }

    /// The parameters' names, top-level types and `required`, without descriptions, enums or nested schemas. The
    /// names must stay: llama.cpp's tool-call parsers keep only the arguments the request's schema lists (with an
    /// empty schema Qwen4's `text` argument arrived as `{}`).
    static func slimSchema(_ parameters: JSONValue) -> JSONValue {
        var props: [String: JSONValue] = [:]
        var out: [String: JSONValue] = ["type": .string("object")]
        if case .object(let o) = parameters {
            if case .object(let p)? = o["properties"] {
                for (name, value) in p {
                    if case .object(let field) = value, let type = field["type"] { props[name] = .object(["type": type]) }
                    else { props[name] = .object([:]) }
                }
            }
            if let required = o["required"] { out["required"] = required }
        }
        out["properties"] = .object(props)
        return .object(out)
    }

    /// The system prompt section ("" when there are no groups or they name no tools).
    public static func promptSection(_ groups: [ToolGroup]) -> String {
        let shown = groups.filter { !$0.tools.isEmpty }
        guard !shown.isEmpty else { return "" }
        let bullets = shown.map { "- \($0.name) (\($0.summary)): \($0.tools.joined(separator: ", "))" }
        return """
        # Deferred tools

        These tools are listed by name only. Before the first call, load their parameters with tool_search: "select:name1,name2", "group:<group>", or a few keywords. Loaded tools stay loaded for this chat.
        """ + "\n" + bullets.joined(separator: "\n")
    }

    /// The names `required` lists in a tool's parameter schema.
    public static func requiredKeys(_ parameters: JSONValue) -> [String] {
        guard case .object(let o) = parameters, case .array(let a)? = o["required"] else { return [] }
        return a.compactMap(\.string)
    }

    /// One spec as one line of JSON {"name":…,"description":…,"parameters":…} with sorted keys.
    public static func json(_ spec: ToolSpec) -> String {
        let value = JSONValue.object(["name": .string(spec.name), "description": .string(spec.description),
                                      "parameters": spec.parameters])
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// `tool_search`: loads the parameters of deferred tools.
public struct ToolSearchTool: AgentTool {
    let deferred: [ToolSpec]
    let groups: [ToolGroup]

    public init(deferred: [ToolSpec], groups: [ToolGroup]) {
        self.deferred = deferred
        self.groups = groups
    }

    public let name = "tool_search"
    public let description = "Load the parameters of deferred tools (listed by name in the system prompt) so you can call them. query: \"select:a,b\" for exact names, \"group:<name>\" for a whole group, or keywords to search names and descriptions."
    public var parameters: JSONValue {
        schema(["query": ("string", "select:a,b, group:<name>, or keywords"),
                "max_results": ("integer", "How many tools to return for keywords (default 5, at most 20)")],
               required: ["query"])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "Load tools: \(try args.required("query"))")
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let query = try args.required("query").trimmingCharacters(in: .whitespacesAndNewlines)
        let byName = Dictionary(deferred.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var found: [ToolSpec] = []
        var unknown: [String] = []
        if query.lowercased().hasPrefix("select:") {
            let names = query.dropFirst("select:".count).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            for n in names {
                if let s = byName[n] { if !found.contains(where: { $0.name == n }) { found.append(s) } } else { unknown.append(n) }
            }
        } else if query.lowercased().hasPrefix("group:") {
            let g = query.dropFirst("group:".count).trimmingCharacters(in: .whitespaces).lowercased()
            if let group = groups.first(where: { $0.name.lowercased() == g }) {
                found = group.tools.compactMap { byName[$0] }
            }
        } else {
            let terms = Self.terms(query)
            let cap = min(max(1, args.int("max_results") ?? 5), 20)
            let scored: [(ToolSpec, Int)] = deferred.compactMap { spec in
                let n = spec.name.lowercased(), d = spec.description.lowercased()
                let score = terms.reduce(0) { $0 + (n.contains($1) ? 3 : 0) + (d.contains($1) ? 1 : 0) }
                return score > 0 ? (spec, score) : nil
            }
            found = scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.name < $1.0.name }.prefix(cap).map(\.0)
        }
        guard !found.isEmpty else {
            var text = "No deferred tool matches \"\(query)\"."
            if !unknown.isEmpty { text += " Not deferred tools: \(unknown.joined(separator: ", "))." }
            let list = groups.map { "\($0.name) (\($0.summary)): \($0.tools.joined(separator: ", "))" }.joined(separator: "; ")
            return ToolOutput(text + " Groups: " + list)
        }
        ctx.markLoaded(found.map(\.name))
        var text = "Loaded \(found.count) tool(s); call them by name.\n<functions>\n"
            + found.map(ToolDeferral.json).joined(separator: "\n") + "\n</functions>"
        if !unknown.isEmpty { text += "\nNot deferred tools: \(unknown.joined(separator: ", "))" }
        return ToolOutput(text)
    }

    /// Lowercase words of a query: letters, digits and `_`.
    static func terms(_ query: String) -> [String] {
        query.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
    }
}
