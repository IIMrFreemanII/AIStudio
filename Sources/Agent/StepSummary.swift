import Foundation

/// The short texts an agent chat shows for a tool call: its result line, its "doing now" text, look-group labels.
public enum StepSummary {
    // MARK: result

    /// The line under a step once it has a result. `status` is "done", "failed", "denied" or "running".
    /// `text` is the tool result text the model got, `detail` the result's detail (ToolOutput.detail, or the preview's
    /// detail when the tool gave none). nil when nothing short is worth showing.
    public static func result(name: String, arguments: String, status: String, text: String, detail: String?) -> String? {
        if status == "running" { return nil }
        if status == "denied" { return "Not allowed" }
        if status == "failed" {
            // A failed test run is more useful as its summary than as "exit status 1".
            if name == "run_command", let tests = testSummary(text) { return tests }
            return firstLine(text).map { cut($0, 120) }
        }
        let args = parse(arguments)
        switch name {
        case "read_file":
            if text == "(empty file)" { return "0 lines" }
            let n = numberedLines(text)
            return n > 0 ? count(n, "line") : nil
        case "write_file":
            guard let content = args?.string("content") else { return nil }
            return count(lineCount(content), "line")
        case "list_files":
            if text.hasPrefix("(no files match)") { return "No files" }
            var n = 0, more = 0
            for line in text.split(separator: "\n") where !line.isEmpty {
                if line.hasPrefix("… ") { more += moreCount(line) } else { n += 1 }
            }
            return n + more > 0 ? count(n + more, "file") : nil
        case "search":
            return searchResult(text)
        case "run_command":
            if let tests = testSummary(text) { return tests }
            if let code = exitCode(text), code != 0 { return "exit code \(code)" }
            return nil
        case "web_search":
            if text.hasPrefix("No results") { return "No results" }
            var n = 0
            for line in text.split(separator: "\n") where isNumberedItem(line) { n += 1 }
            return n > 0 ? count(n, "result") : nil
        case "web_fetch":
            for line in text.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("URL:") { continue }
                return cut(t, 60)
            }
            return nil
        case "task":
            let steps = (detail ?? "").split(separator: "\n").filter { $0.hasPrefix("•") }.count
            return steps > 0 ? "Done · \(count(steps, "step"))" : "Done"
        case "open_page", "edit_file", "multi_edit", "todo_write", "ask_user", "exit_plan", "show_widget", "propose_session", "flow", "draft":
            return nil
        default:
            return firstLine(text).map { cut($0, 80) }
        }
    }

    // MARK: activity

    /// What the agent is doing while this call runs, for the status line: "Reading Parser.swift", "Running swift test",
    /// "Searching for “foo”", "Editing Parser.swift", "Fetching example.com", "Running a subagent: <description>".
    /// Never empty; unknown tools give "Running <name>" with underscores as spaces.
    public static func activity(name: String, arguments: String) -> String {
        let args = parse(arguments)
        func str(_ key: String) -> String? {
            guard let s = args?.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        switch name {
        case "read_file": return "Reading " + (str("path").map(lastComponent) ?? "a file")
        case "write_file": return "Writing " + (str("path").map(lastComponent) ?? "a file")
        case "edit_file", "multi_edit": return "Editing " + (str("path").map(lastComponent) ?? "a file")
        case "diagnostics": return "Checking the project for errors"
        case "list_files":
            if let p = str("path"), p != ".", p != "./", p != "/" { return "Listing " + lastComponent(p) }
            return "Listing files"
        case "search":
            guard let p = str("pattern") else { return "Searching" }
            return "Searching for “\(cut(p, 40))”"
        case "run_command":
            guard let c = str("command") else { return "Running a command" }
            let first = c.split(separator: "\n", omittingEmptySubsequences: true).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? c
            return "Running " + cut(first, 50)
        case "web_search":
            guard let q = str("query") else { return "Searching the web" }
            return "Searching the web for “\(cut(q, 50))”"
        case "web_fetch": return "Fetching " + (str("url").map(hostOrPath) ?? "a page")
        case "open_page": return "Opening " + (str("url").map(hostOrPath) ?? "a page")
        case "task":
            guard let d = str("description") else { return "Running a subagent" }
            return "Running a subagent: " + d
        case "code_graph": return "Looking up the code graph"
        case "use_skill": return str("name").map { "Loading the \($0) skill" } ?? "Loading a skill"
        case "ask_user": return "Waiting for your answer"
        case "exit_plan": return "Waiting for you to approve the plan"
        default:
            let words = name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
            return "Running " + (words.isEmpty ? "a tool" : words)
        }
    }

    // MARK: lookGroup

    /// A look group's label from its calls' tool names, kinds in order of first appearance, joined with ", ",
    /// first letter capitalised: ["read_file","read_file","search"] → "Read 2 files, searched 1 pattern".
    public static func lookGroup(names: [String]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for name in names {
            let kind = lookKind(name)
            if counts[kind] == nil { order.append(kind) }
            counts[kind, default: 0] += 1
        }
        let parts = order.map { phrase($0, counts[$0] ?? 0) }
        let joined = parts.joined(separator: ", ")
        guard let first = joined.first else { return "" }
        return first.uppercased() + joined.dropFirst()
    }

    private static func lookKind(_ name: String) -> String {
        switch name {
        case "read_file", "list_files", "search", "code_graph", "web_search", "web_fetch", "open_page", "use_skill",
             "command_output", "read_terminal", "list_sessions":
            return name
        case "ui_apps", "ui_elements", "ui_screenshot": return "ui"
        default: return "other"
        }
    }

    private static func phrase(_ kind: String, _ n: Int) -> String {
        switch kind {
        case "read_file": return "read \(count(n, "file"))"
        case "list_files": return "listed \(count(n, "folder"))"
        case "search": return "searched \(count(n, "pattern"))"
        case "code_graph": return n == 1 ? "queried the code graph" : "queried the code graph \(n) times"
        case "web_search": return n == 1 ? "searched the web" : "searched the web \(n) times"
        case "web_fetch": return "fetched \(count(n, "page"))"
        case "open_page": return "opened \(count(n, "page"))"
        case "use_skill": return "loaded \(count(n, "skill"))"
        case "command_output": return "checked \(count(n, "command output"))"
        case "read_terminal": return "read the terminal"
        case "list_sessions": return "listed sessions"
        case "ui": return n == 1 ? "looked at the screen" : "looked at the screen \(n) times"
        default: return "ran \(count(n, "other tool"))"
        }
    }

    // MARK: tail

    /// The last `lines` non-empty lines of a command's output (trailing whitespace trimmed per line) and how many
    /// lines (empty or not) came before them. One pass from the end over the UTF-8 bytes; only the kept lines become
    /// Strings. A final newline ends the last line, it doesn't start another.
    public static func tail(_ text: String, lines: Int) -> (lines: [String], hidden: Int) {
        let u = text.utf8
        if u.isEmpty { return ([], 0) }
        let wanted = max(0, lines)
        var kept: [String] = []
        var earliest = u.endIndex
        var lineEnd = u.endIndex
        if u[u.index(before: lineEnd)] == 10 { lineEnd = u.index(before: lineEnd) }
        while kept.count < wanted {
            var s = lineEnd
            while s > u.startIndex, u[u.index(before: s)] != 10 { s = u.index(before: s) }
            var e = lineEnd
            while e > s {
                let b = u[u.index(before: e)]
                if b == 32 || (b >= 9 && b <= 13) { e = u.index(before: e) } else { break }
            }
            if e > s {
                kept.append(String(text[s..<e]))
                earliest = s
            }
            if s == u.startIndex { break }
            lineEnd = u.index(before: s)
        }
        kept.reverse()
        if kept.isEmpty {
            // Nothing kept: every line is hidden.
            var newlines = 0
            for b in u where b == 10 { newlines += 1 }
            return ([], newlines + (u.last == 10 ? 0 : 1))
        }
        var hidden = 0
        for b in u[..<earliest] where b == 10 { hidden += 1 }
        return (kept, hidden)
    }

    // MARK: helpers

    private static func parse(_ json: String) -> ToolArgs? { try? ToolArgs(json: json) }

    private static func cut(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

    private static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    private static func firstLine(_ text: String) -> String? {
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }

    /// Lines of a file's content as written: a final newline doesn't add a line.
    private static func lineCount(_ s: String) -> Int {
        if s.isEmpty { return 0 }
        var n = 1
        for b in s.utf8 where b == 10 { n += 1 }
        return s.utf8.last == 10 ? n - 1 : n
    }

    private static func lastComponent(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    /// "example.com" for an address; "localhost:3000" kept with its port; a file's name for a path.
    private static func hostOrPath(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        if lower.hasPrefix("localhost:") || lower.hasPrefix("127.0.0.1:") {
            return String(s.prefix { $0 != "/" })
        }
        if let url = URL(string: s), let host = url.host, !host.isEmpty {
            let port = url.port.map { ":\($0)" } ?? ""
            return host + port
        }
        return lastComponent(s)
    }

    /// Lines that start with the "%6d\t" prefix read_file gives each line.
    private static func numberedLines(_ text: String) -> Int {
        var n = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var sawDigit = false
            for c in line.utf8 {
                if c == 32, !sawDigit { continue }
                if c >= 48, c <= 57 { sawDigit = true; continue }
                if c == 9, sawDigit { n += 1 }
                break
            }
        }
        return n
    }

    /// The N of a "… N more" or "… N more matches" line.
    private static func moreCount(_ line: Substring) -> Int {
        let parts = line.split(separator: " ")
        return parts.count > 1 ? Int(parts[1]) ?? 0 : 0
    }

    /// "12. title": a numbered web_search result.
    private static func isNumberedItem(_ line: Substring) -> Bool {
        var digits = 0
        var it = line.utf8.makeIterator()
        while let c = it.next() {
            if c >= 48, c <= 57 { digits += 1; continue }
            return digits > 0 && c == 46 && it.next() == 32
        }
        return false
    }

    private static func searchResult(_ text: String) -> String? {
        if text.hasPrefix("(no matches)") { return "No matches" }
        var matches = 0, more = 0
        var files = Set<Substring>()
        var filesKnown = true
        for line in text.split(separator: "\n") {
            if line.hasPrefix("… ") { more += moreCount(line); continue }
            matches += 1
            // path:line:text, or line:text when ripgrep searched a single file.
            guard let colon = line.firstIndex(of: ":") else { filesKnown = false; continue }
            let path = line[..<colon]
            let rest = line[line.index(after: colon)...]
            let digits = rest.prefix { $0.isNumber }
            if path.allSatisfy({ $0.isNumber }) || digits.isEmpty || !rest.dropFirst(digits.count).hasPrefix(":") {
                filesKnown = false
            } else {
                files.insert(path)
            }
        }
        let total = matches + more
        if total == 0 { return nil }
        let base = count(total, "match").replacingOccurrences(of: "matchs", with: "matches")
        return filesKnown && !files.isEmpty ? "\(base) in \(count(files.count, "file"))" : base
    }

    private static func exitCode(_ text: String) -> Int? {
        guard let first = firstLine(text), first.hasPrefix("exit status ") else { return nil }
        return Int(first.dropFirst("exit status ".count))
    }

    private static let xctest = try! NSRegularExpression(pattern: #"Executed (\d+) tests?, with (\d+) failures?"#)
    private static let swiftTesting = try! NSRegularExpression(pattern: #"Test run with (\d+) tests?\b.*\b(passed|failed)\b(?:.* with (\d+) issues?)?"#)
    private static let pytest = try! NSRegularExpression(pattern: #"(\d+ (?:failed|passed|skipped|errors?)(?:, \d+ \w+)*) in [\d.]+s"#)

    private static func groups(_ re: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    /// XCTest, Swift Testing or pytest's summary, from the last lines that have one.
    private static func testSummary(_ text: String) -> String? {
        var checked = 0
        for line in text.split(separator: "\n").reversed() {
            checked += 1
            if checked > 80 { break }
            let s = String(line)
            if s.contains("Executed "), let g = groups(xctest, s), let n = Int(g[0]), let f = Int(g[1]) {
                return f == 0 ? "\(n) passed" : "\(n) tests, \(count(f, "failure"))"
            }
            if s.contains("Test run with "), let g = groups(swiftTesting, s), let n = Int(g[0]) {
                if g[1] == "passed" { return "\(n) passed" }
                if let issues = Int(g[2]) { return "\(n) tests, \(count(issues, "issue"))" }
                return "\(n) tests failed"
            }
            if s.contains(" in "), let g = groups(pytest, s) { return g[0] }
        }
        return nil
    }
}
