import Foundation
import LLMClient

public enum MemoryType: String, Codable, Sendable, CaseIterable { case user, feedback, project, reference }

/// One remembered thing: a markdown file with a small frontmatter.
public struct MemoryEntry: Equatable, Sendable {
    public var name: String
    public var description: String
    public var type: MemoryType
    public var body: String
    public var url: URL

    public init(name: String, description: String, type: MemoryType, body: String, url: URL) {
        self.name = name
        self.description = description
        self.type = type
        self.body = body
        self.url = url
    }
}

/// A folder of memories (`<name>.md`) with an index (`MEMORY.md`) that goes into the agent's system prompt. Every
/// change keeps the file's old text in `.history/`, so the card's Undo can bring it back.
public struct MemoryStore: Equatable, Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    /// ~/Library/Application Support/AIStudio/memory
    public static var base: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AIStudio/memory", isDirectory: true)
    }

    /// A coding chat's memory: one folder per project (its resolved path with "/" as "-").
    public static func project(_ root: URL, base: URL = base) -> MemoryStore {
        let key = root.resolvingSymlinksInPath().path.replacingOccurrences(of: "/", with: "-")
        return MemoryStore(folder: base.appendingPathComponent("projects/\(key)", isDirectory: true))
    }

    /// The memory the Studio agent, its workers, 3D object chats and prompt chats share.
    public static func studio(base: URL = base) -> MemoryStore {
        MemoryStore(folder: base.appendingPathComponent("studio", isDirectory: true))
    }

    /// What the prompt section says the memory is shared by.
    public var scope: String {
        self == Self.studio() ? "shared by the Studio agent, 3D object chats and prompt chats" : "for this project"
    }

    static let indexName = "MEMORY.md"
    var historyFolder: URL { folder.appendingPathComponent(".history", isDirectory: true) }
    var indexURL: URL { folder.appendingPathComponent(Self.indexName) }
    func url(_ name: String) -> URL { folder.appendingPathComponent(name + ".md") }

    /// Lowercase, runs of anything but a-z 0-9 become "-", trimmed of "-", at most 60 characters.
    public static func sanitize(_ name: String) -> String {
        var out = ""
        var dash = false
        for u in name.lowercased().unicodeScalars {
            if (u >= "a" && u <= "z") || (u >= "0" && u <= "9") {
                if dash, !out.isEmpty { out.append("-") }
                dash = false
                out.unicodeScalars.append(u)
            } else {
                dash = true
            }
        }
        var cut = String(out.prefix(60))
        while cut.hasSuffix("-") { cut.removeLast() }
        return cut
    }

    // MARK: reading

    /// Every memory but the index, sorted by name; files without a valid frontmatter are skipped.
    public func list() -> [MemoryEntry] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "md" && $0.lastPathComponent != Self.indexName }
            .compactMap { u in (try? String(contentsOfFile: u.path, encoding: .utf8)).flatMap { Self.parse($0, url: u) } }
            .sorted { $0.name < $1.name }
    }

    public func entry(_ name: String) -> MemoryEntry? {
        let n = Self.sanitize(name)
        guard !n.isEmpty, let text = try? String(contentsOf: url(n), encoding: .utf8) else { return nil }
        return Self.parse(text, url: url(n))
    }

    /// MEMORY.md's first 200 lines ("" when there is none).
    public func index() -> String {
        guard let text = try? String(contentsOf: indexURL, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.count <= 200 ? text : lines.prefix(200).joined(separator: "\n")
    }

    static func parse(_ text: String, url: URL) -> MemoryEntry? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return nil }
        var name: String?, description = "", type: MemoryType?
        for line in lines[1..<end] {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let colon = t.firstIndex(of: ":") else { continue }
            let key = String(t[..<colon])
            var value = t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let f = value.first, (f == "\"" || f == "'"), value.last == f {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "name": name = value
            case "description": description = value
            case "type": type = MemoryType(rawValue: value.lowercased())
            default: break
            }
        }
        guard let name, !name.isEmpty, let type else { return nil }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return MemoryEntry(name: name, description: description, type: type, body: body, url: url)
    }

    // MARK: changing

    /// Saves a memory (a new one, or over the one of that name) and rebuilds the index.
    @discardableResult
    public func write(name: String, description: String, type: MemoryType, body: String) throws -> MemoryEntry {
        let n = Self.sanitize(name)
        guard !n.isEmpty else { throw ToolError("the memory needs a name of letters or digits") }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        let file = url(n)
        let stamp = nextStamp(n)
        if fm.fileExists(atPath: file.path) {
            try fm.copyItem(at: file, to: historyFolder.appendingPathComponent("\(n).\(stamp).md"))
        } else {
            try Data().write(to: historyFolder.appendingPathComponent("\(n).\(stamp).new"))
        }
        let desc = description.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = "---\nname: \(n)\ndescription: \(desc)\nmetadata:\n  type: \(type.rawValue)\n---\n\n\(trimmed)\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try rebuildIndex()
        return MemoryEntry(name: n, description: desc, type: type, body: trimmed, url: file)
    }

    public func delete(_ name: String) throws {
        let n = Self.sanitize(name)
        let file = url(n)
        guard !n.isEmpty, FileManager.default.fileExists(atPath: file.path) else { throw ToolError("no memory named \(name)") }
        try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: historyFolder.appendingPathComponent("\(n).\(nextStamp(n)).md"))
        try FileManager.default.removeItem(at: file)
        try rebuildIndex()
    }

    /// Takes back the last change to a memory. False when there is nothing to undo.
    @discardableResult
    public func undo(_ name: String) throws -> Bool {
        let n = Self.sanitize(name)
        guard !n.isEmpty, let (item, _) = history(n).last else { return false }
        let fm = FileManager.default
        if item.pathExtension == "new" {
            if fm.fileExists(atPath: url(n).path) { try fm.removeItem(at: url(n)) }
        } else {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: url(n).path) { try fm.removeItem(at: url(n)) }
            try fm.copyItem(at: item, to: url(n))
        }
        try fm.removeItem(at: item)
        try rebuildIndex()
        return true
    }

    /// The history items of a memory, oldest first.
    private func history(_ n: String) -> [(URL, Int)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: historyFolder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { u -> (URL, Int)? in
            let parts = u.lastPathComponent.components(separatedBy: ".")
            guard parts.count == 3, parts[0] == n, ["md", "new"].contains(parts[2]), let ms = Int(parts[1]) else { return nil }
            return (u, ms)
        }.sorted { $0.1 < $1.1 }
    }

    /// The current time in ms, bumped past the memory's newest history item so two changes in one ms stay apart.
    private func nextStamp(_ n: String) -> Int {
        max(Int(Date().timeIntervalSince1970 * 1000), (history(n).last?.1 ?? 0) + 1)
    }

    private func rebuildIndex() throws {
        let lines = list().map { "- [\($0.name)](\($0.name).md) — \($0.description)" }
        if lines.isEmpty {
            try? FileManager.default.removeItem(at: indexURL)
        } else {
            try (lines.joined(separator: "\n") + "\n").write(to: indexURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: prompt and tools

    public static func promptSection(_ store: MemoryStore, scope: String) -> String {
        let index = store.index().trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        # Memory

        You have a memory that lasts across chats, \(scope). Its index is below: one line per memory. When a line is relevant, read the memory with memory_read.
        Save with memory_write what will matter in later chats: who the user is and what they prefer (type user), corrections and ways of working they confirmed, with why (feedback), facts about ongoing work that the files don't show (project), and pointers to outside resources (reference). Don't save what the project's files or git history already record, secrets, or details that only matter in this chat. Update an existing memory rather than adding a near-duplicate, and delete one that turns out wrong. Say in a few words when you save something.

        ## Index
        \(index.isEmpty ? "(no memories yet)" : index)
        """
    }

    public static func tools(_ store: MemoryStore) -> [any AgentTool] {
        [MemoryWriteTool(store: store), MemoryReadTool(store: store), MemoryDeleteTool(store: store)]
    }
}

public struct MemoryWriteTool: AgentTool {
    public let store: MemoryStore
    public init(store: MemoryStore) { self.store = store }
    public let name = "memory_write"
    public let description = "Save or update a memory that lasts across chats. Use the same name to replace an existing memory. The description is one line that decides later whether the memory is relevant."
    public var parameters: JSONValue {
        schema(["name": ("string", "short-kebab-case"),
                "description": ("string", "One line used to decide relevance"),
                "content": ("string", "The memory itself, in markdown")],
               required: ["name", "description", "type", "content"],
               extra: ["type": .object(["type": .string("string"),
                                        "enum": .array(MemoryType.allCases.map { .string($0.rawValue) }),
                                        "description": .string("user, feedback, project or reference")])])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "Save memory \(MemoryStore.sanitize(args.string("name") ?? ""))", detail: args.string("content"))
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let raw = try args.required("name")
        let description = try args.required("description")
        guard let type = MemoryType(rawValue: (try args.required("type")).lowercased()) else {
            throw ToolError("type must be one of: \(MemoryType.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        let content = try args.required("content")
        let e = try store.write(name: raw, description: description, type: type, body: content)
        return ToolOutput("Saved memory \(e.name).", detail: e.description)
    }
}

public struct MemoryReadTool: AgentTool {
    public let store: MemoryStore
    public init(store: MemoryStore) { self.store = store }
    public let name = "memory_read"
    public let description = "Read one memory from the index by name."
    public var parameters: JSONValue { schema(["name": ("string", "The memory's name, as in the index")], required: ["name"]) }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "Read memory \(MemoryStore.sanitize(args.string("name") ?? ""))")
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let name = try args.required("name")
        guard let e = store.entry(name) else {
            let names = store.list().map(\.name)
            return ToolOutput("There is no memory named \(name). " + (names.isEmpty ? "There are no memories." : "The memories are: \(names.joined(separator: ", "))."),
                              isError: true)
        }
        return ToolOutput("\(e.name) (\(e.type.rawValue)): \(e.description)\n\n\(e.body)")
    }
}

public struct MemoryDeleteTool: AgentTool {
    public let store: MemoryStore
    public init(store: MemoryStore) { self.store = store }
    public let name = "memory_delete"
    public let description = "Delete a memory that turned out wrong or is no longer true."
    public var parameters: JSONValue { schema(["name": ("string", "The memory's name, as in the index")], required: ["name"]) }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "Delete memory \(args.string("name") ?? "")")
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let name = try args.required("name")
        try store.delete(name)
        return ToolOutput("Deleted memory \(MemoryStore.sanitize(name)).")
    }
}
