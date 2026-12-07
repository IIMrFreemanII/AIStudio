import Foundation
import LLMClient

/// Builds or type-checks the project and returns only its diagnostics as `path:line:col: severity: message` lines.
public struct DiagnosticsTool: AgentTool {
    public init() {}
    public let name = "diagnostics"
    public let description = "Build or type-check the project and list its errors (and warnings if asked) as path:line:col lines. Finds the checker from the project's files (Swift package, Xcode project, TypeScript, Rust, Go, Python); pass command to use your own. Use it after edits instead of reading long build output."
    public var parameters: JSONValue {
        .object([
            "type": .string("object"), "required": .array([]),
            "properties": .object([
                "command": .object(["type": .string("string"), "description": .string("Run this instead of the detected checker")]),
                "paths": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                  "description": .string("Only diagnostics in files under these project-relative paths")]),
                "warnings": .object(["type": .string("boolean"), "description": .string("Also list warnings (default false)")]),
                "timeout": .object(["type": .string("integer"), "description": .string("Seconds before it is stopped (default 300, at most 900)")]),
            ]),
        ])
    }
    public let effect = ToolEffect.execute

    public enum Kind: String, Sendable { case swift, xcode, typescript, rust, go, python }

    public struct Diagnostic: Equatable, Sendable {
        public var path: String
        public var line: Int
        public var column: Int?
        public var severity: String
        public var message: String
        public init(path: String, line: Int, column: Int?, severity: String, message: String) {
            self.path = path; self.line = line; self.column = column; self.severity = severity; self.message = message
        }
    }

    // MARK: detection

    static func hasExecutable(_ name: String) -> Bool {
        ShellRunner.loginPath.split(separator: ":").contains {
            FileManager.default.isExecutableFile(atPath: URL(fileURLWithPath: String($0)).appendingPathComponent(name).path)
        }
    }

    /// The checker for the project at `root` (first match wins). For an Xcode project the command is the generic
    /// build; `run` swaps in the first scheme from `xcodebuild -list`.
    public static func detect(root: URL) -> (command: String, kind: Kind)? {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        if names.contains("Package.swift") { return ("swift build 2>&1", .swift) }
        if names.contains(where: { $0.hasSuffix(".xcworkspace") || $0.hasSuffix(".xcodeproj") }) {
            return ("xcodebuild -quiet build 2>&1", .xcode)
        }
        if names.contains("tsconfig.json") { return ("npx --no-install tsc --noEmit --pretty false -p . 2>&1", .typescript) }
        if names.contains("Cargo.toml") { return ("cargo check --message-format short 2>&1", .rust) }
        if names.contains("go.mod") { return ("go vet ./... 2>&1", .go) }
        if names.contains(where: { ["pyproject.toml", "setup.py", "requirements.txt"].contains($0) || $0.hasSuffix(".py") }) {
            if hasExecutable("pyright") { return ("pyright 2>&1", .python) }
            if hasExecutable("ruff") { return ("ruff check --output-format concise 2>&1", .python) }
            return ("python3 -m compileall -q . 2>&1", .python)
        }
        return nil
    }

    // MARK: parsing

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let clang = re(#"^\s*(.+?):(\d+):(\d+): (error|warning|note)(\[[^\]]+\])?: (.+)$"#)
    private static let tsc = re(#"^\s*(.+?)\((\d+),(\d+)\): (error|warning) (TS\d+): (.+)$"#)
    private static let pyright = re(#"^\s*(.+?):(\d+):(\d+) - (error|warning|information): (.+)$"#)
    private static let ruff = re(#"^\s*(.+?):(\d+):(\d+): ([A-Z]+\d+) (.+)$"#)
    private static let goVet = re(#"^\s*(.+?\.go):(\d+):(\d+): (.+)$"#)
    private static let pyFile = re(#"^\s*File "(.+?)", line (\d+)"#)
    private static let pyError = re(#"^\s*(\w+Error): (.+)$"#)

    private static func groups(_ r: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }

    static func relative(_ path: String, root: URL) -> String {
        var p = path
        for base in Set([root.path, root.standardizedFileURL.path, root.resolvingSymlinksInPath().path]) where p.hasPrefix(base + "/") {
            p = String(p.dropFirst(base.count + 1))
            break
        }
        while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
        return p
    }

    /// Diagnostics found in a checker's output. Notes are dropped; the rest keep their order, without duplicates.
    public static func parse(_ output: String, root: URL) -> [Diagnostic] {
        var out: [Diagnostic] = []
        var seen = Set<String>()
        func add(_ path: String, _ line: String, _ col: String?, _ sev: String, _ msg: String) {
            let severity = sev == "information" ? "note" : sev
            guard severity != "note", let l = Int(line) else { return }
            let d = Diagnostic(path: relative(path, root: root), line: l, column: col.flatMap(Int.init), severity: severity,
                               message: msg.trimmingCharacters(in: .whitespaces))
            if seen.insert("\(d.path)|\(d.line)|\(d.column ?? -1)|\(d.message)").inserted { out.append(d) }
        }
        let lines = output.components(separatedBy: "\n")
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if let g = groups(clang, line) { add(g[0], g[1], g[2], g[3], g[5]) }
            else if let g = groups(tsc, line) { add(g[0], g[1], g[2], g[3], "\(g[4]): \(g[5])") }
            else if let g = groups(pyright, line) { add(g[0], g[1], g[2], g[3], g[4]) }
            else if let g = groups(ruff, line) { add(g[0], g[1], g[2], "error", "\(g[3]) \(g[4])") }
            else if let g = groups(goVet, line) { add(g[0], g[1], g[2], "error", g[3]) }
            else if let g = groups(pyFile, line) {
                for next in lines[(i + 1)..<min(lines.count, i + 5)] {
                    if let e = groups(pyError, next) { add(g[0], g[1], nil, "error", "\(e[0]): \(e[1])"); break }
                }
            }
        }
        return out
    }

    // MARK: tool

    static func stringList(_ v: Any?) -> [String] {
        if let a = v as? [String] { return a }
        if let s = v as? String {
            if let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String] { return d }
            return s.isEmpty ? [] : [s]
        }
        return []
    }

    func resolveCommand(_ args: ToolArgs, _ ctx: ToolContext) throws -> (command: String, kind: Kind?) {
        if let c = args.string("command")?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return (c, nil) }
        guard let d = Self.detect(root: ctx.root) else {
            throw ToolError("Couldn't tell how to check this project; pass command (for example the project's build or lint command).")
        }
        return (d.command, d.kind)
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let (cmd, _) = try resolveCommand(args, ctx)
        return ToolPreview(kind: .command, title: "Run diagnostics: " + cmd.replacingOccurrences(of: " 2>&1", with: ""),
                           detail: cmd, paths: [ctx.root], command: cmd)
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        var (cmd, kind) = try resolveCommand(args, ctx)
        let timeout = TimeInterval(min(900, max(1, args.int("timeout") ?? 300)))
        if kind == .xcode {
            let listCmd = ctx.sandbox != nil ? CommandSandbox.withoutInnerSandbox("xcodebuild -list -json 2>/dev/null")
                : "xcodebuild -list -json 2>/dev/null"
            let list = await ShellRunner(sandbox: ctx.sandbox).run(listCmd, cwd: ctx.root, timeout: 60)
            if list.status == 0, let scheme = Self.firstScheme(list.output) {
                cmd = "xcodebuild -scheme \(shellQuote(scheme)) -destination 'generic/platform=macOS' -quiet build 2>&1"
            }
        }
        let id = ctx.callID
        let sink = ctx.onOutput
        let started = Date()
        if ctx.sandbox != nil { cmd = CommandSandbox.withoutInnerSandbox(cmd) }  // swift/xcodebuild can't nest sandboxes
        let r = await ShellRunner(sandbox: ctx.sandbox).run(cmd, cwd: ctx.root, timeout: timeout) { chunk in sink?(id, chunk) }
        let seconds = Int(Date().timeIntervalSince(started).rounded())
        if r.status == 127, r.output.contains("command not found") {
            throw ToolError(r.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let wantWarnings = args.bool("warnings")
        let filters = Self.stringList(args.raw["paths"]).map { Self.relative($0, root: ctx.root) }
        var all = Self.parse(r.output, root: ctx.root)
        if !filters.isEmpty { all = all.filter { d in filters.contains { d.path.hasPrefix($0) } } }
        let errors = all.filter { $0.severity == "error" }, warnings = all.filter { $0.severity == "warning" }
        let order: (Diagnostic, Diagnostic) -> Bool = { ($0.path, $0.line, $0.column ?? 0) < ($1.path, $1.line, $1.column ?? 0) }
        let listed = errors.sorted(by: order) + (wantWarnings ? warnings.sorted(by: order) : [])

        var status = "exited \(r.status)"
        if r.timedOut { status = "stopped after \(Int(timeout)) s (timeout)" }
        if r.cancelled { status = "stopped (cancelled)" }
        var head = "\(errors.count) \(errors.count == 1 ? "error" : "errors"), \(warnings.count) \(warnings.count == 1 ? "warning" : "warnings")"
        head += " — `\(cmd.replacingOccurrences(of: " 2>&1", with: ""))` \(status) in \(seconds) s"
        if !wantWarnings, !warnings.isEmpty { head += " (warnings not listed; pass warnings: true)" }
        if cmd.contains("compileall") { head += "\n(Only Python syntax errors are checked: no pyright or ruff found.)" }

        var text = head
        if listed.isEmpty {
            if r.status != 0 || r.timedOut || r.cancelled {
                let tail = r.output.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n")
                text += "\nThe command failed but no diagnostics could be read from its output. Its last lines:\n"
                text += tail.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = "No errors.\n" + head
            }
        } else {
            let lines = listed.prefix(100).map { d in
                "\(d.path):\(d.line)" + (d.column.map { ":\($0)" } ?? "") + ": \(d.severity): \(d.message)"
            }
            text += "\n" + lines.joined(separator: "\n")
            if listed.count > 100 { text += "\n… \(listed.count - 100) more" }
        }
        return ToolOutput(text)
    }

    static func firstScheme(_ json: String) -> String? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        for key in ["workspace", "project"] {
            if let s = (o[key] as? [String: Any])?["schemes"] as? [String], let f = s.first { return f }
        }
        return nil
    }
}
