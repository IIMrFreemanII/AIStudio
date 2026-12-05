import Foundation

/// The instruction files an agent reads: the user's own (all projects), the project's, and the ones in subfolders
/// (added the first time the agent reads a file there). `@path` lines in them pull in other files.
public enum InstructionFiles {
    public struct File: Equatable, Sendable {
        public enum Scope: String, Sendable { case user, project, folder, imported }
        /// Where it is (resolved).
        public var url: URL
        /// How the prompt names it: `~/.claude/CLAUDE.md`, `AGENTS.md`, `Sources/App/CLAUDE.md`.
        public var label: String
        public var text: String
        public var scope: Scope
    }

    /// The names looked for in a folder, in this order.
    public static let names = ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"]
    /// Subfolders only have these (a `.claude` folder there is something else).
    static let folderNames = ["AGENTS.md", "CLAUDE.md"]
    /// The most of one file that goes into the prompt, and of all files together.
    public static let maxFile = 20_000
    public static let maxTotal = 60_000
    /// How deep `@path` imports go (an import in an import… counts one level each).
    public static let maxImportDepth = 5

    /// ~/Library/Application Support/AIStudio/AGENTS.md: the user's instructions for every AIStudio agent.
    public static var appFile: URL { SkillStore.personalFolder.deletingLastPathComponent().appendingPathComponent("AGENTS.md") }

    /// The user's own files, read in every project: Claude Code's `~/.claude/CLAUDE.md`, then AIStudio's.
    public static func userFiles(home: URL = URL(fileURLWithPath: NSHomeDirectory()), app: URL = appFile) -> [URL] {
        [home.appendingPathComponent(".claude/CLAUDE.md"), app]
    }

    /// Every file for a chat in `root`: the user's, then the project's, each followed by what it imports. The same
    /// file (or an AGENTS.md that is a link to CLAUDE.md, or two copies with the same text) comes once.
    public static func load(root: URL?, user: [URL] = userFiles(), home: URL = URL(fileURLWithPath: NSHomeDirectory()))
        -> [File]
    {
        var out: [File] = []
        var seen = Seen()
        for url in user {
            add(url, scope: .user, label: tildePath(url, home: home), root: root, home: home, depth: 0, into: &out, seen: &seen)
        }
        if let root {
            for name in names {
                add(root.appendingPathComponent(name), scope: .project, label: name, root: root, home: home, depth: 0,
                    into: &out, seen: &seen)
            }
        }
        return out
    }

    /// The files in the folders between `file` and `root` (not root itself, which `load` read) that aren't in
    /// `seen` yet, outermost first; adds them to `seen`. Empty for files outside the project.
    public static func forFolders(of file: URL, root: URL, seen: inout Set<String>,
                                  home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> [File] {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        var dir = file.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        var dirs: [URL] = []
        while dir.path.hasPrefix(rootPath + "/"), dir.path != rootPath {
            dirs.append(dir)
            dir = dir.deletingLastPathComponent()
        }
        var out: [File] = []
        var local = Seen(paths: seen)
        for d in dirs.reversed() {
            for name in folderNames {
                let url = d.appendingPathComponent(name)
                let label = String(url.path.dropFirst(rootPath.count + 1))
                add(url, scope: .folder, label: label, root: root, home: home, depth: 0, into: &out, seen: &local)
            }
        }
        seen = local.paths
        return out
    }

    /// The prompt section for `files`: each under its own heading, cut to the limits.
    public static func promptSection(_ files: [File], heading: String = "Instructions") -> String {
        guard !files.isEmpty else { return "" }
        var total = 0
        var parts: [String] = []
        for f in files {
            guard total < maxTotal else {
                parts.append("(\(f.label) and later files left out: the instructions are over \(maxTotal / 1000)k characters)")
                break
            }
            var text = f.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count > maxFile { text = String(text.prefix(maxFile)) + "\n… [cut at \(maxFile / 1000)k characters]" }
            if total + text.count > maxTotal { text = String(text.prefix(maxTotal - total)) + "\n… [cut]" }
            total += text.count
            let what = switch f.scope {
            case .user: "your instructions for every project"
            case .project: "the project's instructions"
            case .folder: "instructions for this folder"
            case .imported: "imported"
            }
            parts.append("# \(heading) (\(f.label), \(what))\n\n" + text)
        }
        return parts.joined(separator: "\n\n")
    }

    /// The user's AIStudio-wide instructions (`appFile` and what it imports) as a prompt section, for the agents that
    /// work in the app rather than a project (Studio agent, 3D object chats); "" when there are none.
    public static func appSection(app: URL = appFile) -> String {
        let section = promptSection(load(root: nil, user: [app]))
        return section.isEmpty ? "" : "\n\n" + section
    }

    // MARK: reading

    struct Seen {
        var paths: Set<String> = []
        var texts: Set<Int> = []
    }

    private static func add(_ url: URL, scope: File.Scope, label: String, root: URL?, home: URL, depth: Int,
                            into out: inout [File], seen: inout Seen) {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard !seen.paths.contains(resolved.path),
              let data = FileManager.default.contents(atPath: resolved.path),
              data.count < 2_000_000,
              let text = String(data: data, encoding: .utf8) else { return }
        seen.paths.insert(resolved.path)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, seen.texts.insert(trimmed.hashValue).inserted else { return }
        out.append(File(url: resolved, label: label, text: text, scope: scope))
        guard depth < maxImportDepth else { return }
        let dir = resolved.deletingLastPathComponent()
        for path in imports(in: text) {
            guard let target = importURL(path, from: dir, root: root, home: home) else { continue }
            let label = root.flatMap { r -> String? in
                let rp = r.standardizedFileURL.resolvingSymlinksInPath().path
                return target.path.hasPrefix(rp + "/") ? String(target.path.dropFirst(rp.count + 1)) : nil
            } ?? tildePath(target, home: home)
            add(target, scope: .imported, label: label, root: root, home: home, depth: depth + 1, into: &out, seen: &seen)
        }
    }

    /// The `@path` references in `text`, in order: an `@` at the start of a word followed by a path, outside code
    /// blocks and inline code. E-mail addresses and `@name` mentions without a slash or a dot don't count.
    public static func imports(in text: String) -> [String] {
        var out: [String] = []
        var inFence = false
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle(); continue }
            if inFence { continue }
            // Drop inline code spans.
            var plain = ""
            var inCode = false
            for c in line {
                if c == "`" { inCode.toggle(); plain.append(" "); continue }
                plain.append(inCode ? " " : c)
            }
            let chars = Array(plain)
            var i = 0
            while i < chars.count {
                if chars[i] == "@", i == 0 || chars[i - 1].isWhitespace || "([".contains(chars[i - 1]) {
                    var j = i + 1
                    while j < chars.count, !chars[j].isWhitespace, !")],;".contains(chars[j]) { j += 1 }
                    var path = String(chars[(i + 1)..<j])
                    while let last = path.last, ".:!?".contains(last) { path.removeLast() }
                    if !path.isEmpty, path.contains("/") || path.contains("."), !path.contains("@") { out.append(path) }
                    i = j
                } else {
                    i += 1
                }
            }
        }
        return out
    }

    /// Where an import points, if it may be read: inside the project or the user's home folder, and not a folder.
    static func importURL(_ path: String, from dir: URL, root: URL?, home: URL) -> URL? {
        let url: URL
        if path.hasPrefix("~/") {
            url = home.appendingPathComponent(String(path.dropFirst(2)))
        } else if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else {
            url = dir.appendingPathComponent(path)
        }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPath = root?.standardizedFileURL.resolvingSymlinksInPath().path
        let inside = resolved.path.hasPrefix(homePath + "/") || rootPath.map { resolved.path.hasPrefix($0 + "/") } == true
        return inside ? resolved : nil
    }

    static func tildePath(_ url: URL, home: URL) -> String {
        let h = home.standardizedFileURL.resolvingSymlinksInPath().path
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        return p.hasPrefix(h + "/") ? "~/" + p.dropFirst(h.count + 1) : p
    }
}

/// The subfolder instruction files one chat has already been given (they're added to a `read_file` result once).
public final class InstructionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<String> = []
    public init() {}

    /// The new files for a read of `file` in `root`, marked as given.
    public func take(for file: URL, root: URL) -> [InstructionFiles.File] {
        lock.withLock { InstructionFiles.forFolders(of: file, root: root, seen: &seen) }
    }

    /// Forgets them all (the conversation was compacted or cleared: the model no longer has them).
    public func reset() { lock.withLock { seen = [] } }
}
