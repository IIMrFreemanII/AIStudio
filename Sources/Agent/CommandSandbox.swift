import AIStudioLibrary
import Foundation

/// The macOS sandbox (`sandbox-exec`) the agent's shell commands run in: they may write only in the project,
/// temporary folders and tool caches. Reading and the network stay open.
public struct CommandSandbox: Sendable, Equatable {
    /// Folders (subpaths) commands may write in; symlinks resolved.
    public var writable: [URL]

    public init(writable: [URL]) { self.writable = writable }

    public static let defaultsKey = "agent.sandboxCommands"
    public static var enabledByUser: Bool { AppDefaults.shared.object(forKey: defaultsKey) as? Bool ?? true }

    /// The note added to a failed sandboxed command's output when it looks like a sandbox denial.
    public static let deniedHint = "(This command ran in the sandbox, which lets commands write only in the project, temporary and cache folders. If it has to write somewhere else, run it again with sandbox: false; the user will be asked.)"

    /// SwiftPM and Xcode build package manifests in their own sandbox, which can't start inside this one
    /// ("sandbox-exec: sandbox_apply: Operation not permitted").
    public static func looksNested(_ output: String) -> Bool { output.contains("sandbox_apply") }

    public static let nestedHint = "(swift and xcodebuild start their own sandbox for package manifests, which can't start inside this one. Run it again with --disable-sandbox after swift build/test/run/package, or with -IDEPackageSupportDisableManifestSandbox=YES after xcodebuild: that's safe, the command still runs in this sandbox.)"

    /// `command` with the flag that turns off SwiftPM's or Xcode's own manifest sandbox, when it starts with
    /// `swift build|test|run|package` or `xcodebuild` (and doesn't have the flag yet); other commands unchanged.
    public static func withoutInnerSandbox(_ command: String) -> String {
        let t = command.trimmingCharacters(in: .whitespaces)
        for sub in ["swift build", "swift test", "swift run", "swift package"] where t.hasPrefix(sub + " ") || t == sub {
            if t.contains("--disable-sandbox") { return command }
            return sub + " --disable-sandbox" + t.dropFirst(sub.count)
        }
        if t.hasPrefix("xcodebuild "), !t.contains("IDEPackageSupportDisableManifestSandbox") {
            return "xcodebuild -IDEPackageSupportDisableManifestSandbox=YES" + t.dropFirst("xcodebuild".count)
        }
        return command
    }

    public static func looksDenied(_ output: String) -> Bool {
        // zsh writes "operation not permitted" in lower case, most tools capitalise it.
        let t = output.lowercased()
        return t.contains("operation not permitted") || t.contains("deny(1) file-write") || t.contains("read-only file system")
    }

    public static func forProject(_ root: URL, home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> CommandSandbox {
        var paths: [String] = [root.path]
        // A git worktree: its `.git` is a file pointing into the main repo's `.git/worktrees/<name>`.
        let dotGit = root.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir), !isDir.boolValue,
           let text = try? String(contentsOf: dotGit, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) {
            let dir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            if !dir.isEmpty {
                if dir.contains("/worktrees/") {
                    paths.append(URL(fileURLWithPath: dir).deletingLastPathComponent().deletingLastPathComponent().path)
                } else {
                    paths.append(dir)
                }
            }
        }
        paths += [FileManager.default.temporaryDirectory.path, "/private/tmp", "/private/var/folders"]
        for sub in ["Library/Caches", "Library/Developer", ".cache", ".npm", ".cargo", ".rustup", "go", ".gradle", ".bun",
                    "Library/pnpm", ".swiftpm", "Library/org.swift.swiftpm"] {
            paths.append(home.appendingPathComponent(sub).path)
        }
        var seen = Set<String>()
        var out: [URL] = []
        for p in paths where !p.isEmpty {
            let resolved = URL(fileURLWithPath: Self.realPath(p))
            if resolved.path.isEmpty || !seen.insert(resolved.path).inserted { continue }
            out.append(resolved)
        }
        return CommandSandbox(writable: out)
    }

    /// The SBPL profile text.
    public var profile: String {
        var s = "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n"
        for url in writable { s += "  (subpath \"\(Self.escape(url.path))\")\n" }
        s += "  (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/dtracehelper\") (literal \"/dev/random\") (literal \"/dev/urandom\")\n"
        s += "  (regex #\"^/dev/tty\") (regex #\"^/dev/fd/\") (regex #\"^/dev/ptmx$\") (regex #\"^/dev/ttys\"))\n"
        return s
    }

    /// The path with symlinks resolved the way the kernel sees it (`/var` is `/private/var`; Foundation's
    /// `resolvingSymlinksInPath` strips that prefix, which a sandbox profile doesn't match). Missing paths stay as given.
    static func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(r) }
        return String(cString: r)
    }

    static func escape(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
