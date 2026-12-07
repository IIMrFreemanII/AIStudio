import Agent
import AIStudioAppCore
import ChatKit
import Foundation
import LLMClient
import NodesRemote

// MARK: - Task format

/// One check of an eval task (see Tests/AgentEvals/README.md).
struct EvalCheck {
    enum Kind {
        case command(String, exit: Int32)
        case fileContains(String, String)
        case fileNotContains(String, String)
        case fileExists(String, Bool)
        case unchanged(String)
        case reply(String)
        case tool(String)
        case noTool(String)
    }
    var kind: Kind
    var soft: Bool

    var title: String {
        func short(_ s: String, _ n: Int = 48) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }
        switch kind {
        case .command(let c, let e): return "command `\(short(c))` exit \(e)"
        case .fileContains(let f, let t): return "\(f) contains \"\(short(t, 24))\""
        case .fileNotContains(let f, let t): return "\(f) not contains \"\(short(t, 24))\""
        case .fileExists(let f, let b): return "\(f) \(b ? "exists" : "absent")"
        case .unchanged(let f): return "\(f) unchanged"
        case .reply(let t): return "reply has \"\(short(t, 24))\""
        case .tool(let n): return "tool \(n) called"
        case .noTool(let n): return "tool \(n) not called"
        }
    }
}

struct EvalStep { var prompt: String; var newChat: Bool; var timeLimit: TimeInterval }

struct EvalTask {
    var suite: String
    var name: String
    var dir: URL
    var steps: [EvalStep]
    var mode: PermissionMode
    var template: [String]
    var trustProject: Bool
    var checks: [EvalCheck]
}

struct EvalInvalid: Error, ExpressibleByStringInterpolation {
    var why: String
    init(stringLiteral value: String) { why = value }
}

enum EvalTaskLoader {
    private static let topKeys: Set<String> = ["agent", "steps", "mode", "template", "trustProject", "checks"]
    private static let stepKeys: Set<String> = ["prompt", "newChat", "timeLimit"]
    private static let checkKeys: Set<String> = ["command", "exit", "file", "contains", "notContains", "exists", "unchanged", "reply", "tool", "noTool", "soft"]

    /// Parses `dir/task.json`; the error string says why a task is invalid.
    static func load(suite: String, dir: URL) -> Result<EvalTask, EvalInvalid> {
        let file = dir.appendingPathComponent("task.json")
        guard let data = try? Data(contentsOf: file) else { return .failure("no task.json") }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failure("task.json is not a JSON object") }
        if let bad = Set(obj.keys).subtracting(topKeys).sorted().first { return .failure("unknown key \"\(bad)\"") }
        let agent = obj["agent"] as? String ?? "coding"
        guard agent == "coding" else { return .failure("agent \"\(agent)\" is not supported yet") }
        guard let rawSteps = obj["steps"] as? [[String: Any]], !rawSteps.isEmpty else { return .failure("steps is missing or empty") }
        var steps: [EvalStep] = []
        for s in rawSteps {
            if let bad = Set(s.keys).subtracting(stepKeys).sorted().first { return .failure("unknown step key \"\(bad)\"") }
            guard let p = s["prompt"] as? String else { return .failure("a step has no prompt") }
            steps.append(EvalStep(prompt: p, newChat: s["newChat"] as? Bool ?? false, timeLimit: (s["timeLimit"] as? NSNumber)?.doubleValue ?? 600))
        }
        let modeRaw = obj["mode"] as? String ?? "bypass"
        guard let mode = PermissionMode(rawValue: modeRaw) else { return .failure("unknown mode \"\(modeRaw)\"") }
        var checks: [EvalCheck] = []
        for c in obj["checks"] as? [[String: Any]] ?? [] {
            if let bad = Set(c.keys).subtracting(checkKeys).sorted().first { return .failure("unknown check key \"\(bad)\"") }
            let soft = c["soft"] as? Bool ?? false
            let kind: EvalCheck.Kind
            if let cmd = c["command"] as? String {
                kind = .command(cmd, exit: Int32((c["exit"] as? NSNumber)?.intValue ?? 0))
            } else if let f = c["file"] as? String {
                if let t = c["contains"] as? String { kind = .fileContains(f, t) }
                else if let t = c["notContains"] as? String { kind = .fileNotContains(f, t) }
                else if let b = c["exists"] as? Bool { kind = .fileExists(f, b) }
                else { return .failure("file check on \"\(f)\" needs contains, notContains or exists") }
            } else if let f = c["unchanged"] as? String { kind = .unchanged(f)
            } else if let t = c["reply"] as? String { kind = .reply(t)
            } else if let n = c["tool"] as? String { kind = .tool(n)
            } else if let n = c["noTool"] as? String { kind = .noTool(n)
            } else { return .failure("a check has no known kind") }
            checks.append(EvalCheck(kind: kind, soft: soft))
        }
        return .success(EvalTask(suite: suite, name: dir.lastPathComponent, dir: dir, steps: steps, mode: mode,
                                 template: obj["template"] as? [String] ?? [], trustProject: obj["trustProject"] as? Bool ?? false,
                                 checks: checks))
    }

    /// The suites under `root`: `root` itself when it holds task folders, else each subfolder that does.
    static func suites(under root: URL) -> [(name: String, dir: URL)] {
        let fm = FileManager.default
        func subdirs(_ u: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        func hasTasks(_ u: URL) -> Bool { subdirs(u).contains { fm.fileExists(atPath: $0.appendingPathComponent("task.json").path) } }
        if hasTasks(root) { return [(root.lastPathComponent, root)] }
        return subdirs(root).filter(hasTasks).map { ($0.lastPathComponent, $0) }
    }
}

// MARK: - Results

struct EvalCheckResult: Codable { var name: String; var passed: Bool; var soft: Bool; var note: String }

struct EvalRunResult: Codable {
    var passed = false
    var checks: [EvalCheckResult] = []
    var seconds = 0.0
    var assistantTurns = 0
    var toolCalls = 0
    var toolErrors = 0
    var toolNames: [String] = []
    var promptTokens = 0
    var completionTokens = 0
    var timedOut = false
    var error: String?
}

struct EvalTaskResult: Codable { var suite: String; var name: String; var invalid: String?; var results: [EvalRunResult] }

struct EvalFile: Codable {
    var model: String
    var date: String
    var runs: Int
    var effort: String
    var tasks: [EvalTaskResult]
}

// MARK: - Runner

extension SmokeTest {
    /// `--eval-agents <dir> --eval-model <gguf> [--eval-runs N] [--eval-tasks a,b] [--eval-out dir] [--eval-effort e] [--eval-keep]`.
    /// Returns false only for harness errors; failing tasks are data.
    static func runAgentEval(_ model: AppModel, agents: String) async -> Bool {
        func say(_ s: String) { print("[eval] \(s)"); fflush(stdout) }
        let fm = FileManager.default
        guard let gguf = argument("--eval-model") else { say("FAIL: --eval-model <model.gguf> is required"); return false }
        var runs = 3
        if let r = argument("--eval-runs") {
            guard let n = Int(r), n > 0 else { say("FAIL: bad --eval-runs \(r)"); return false }
            runs = n
        }
        let only = argument("--eval-tasks").map { Set($0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }) }
        let outDir = URL(fileURLWithPath: argument("--eval-out") ?? "build/evals", relativeTo: URL(fileURLWithPath: fm.currentDirectoryPath)).standardizedFileURL
        let keep = CommandLine.arguments.contains("--eval-keep")
        let root = URL(fileURLWithPath: agents, relativeTo: URL(fileURLWithPath: fm.currentDirectoryPath)).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { say("FAIL: no such folder \(root.path)"); return false }

        // Load the tasks.
        var tasks: [EvalTask] = []
        var results: [EvalTaskResult] = []
        for suite in EvalTaskLoader.suites(under: root) {
            let dirs = ((try? fm.contentsOfDirectory(at: suite.dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("task.json").path) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for d in dirs where only?.contains(d.lastPathComponent) ?? true {
                switch EvalTaskLoader.load(suite: suite.name, dir: d) {
                case .success(let t): tasks.append(t)
                case .failure(let bad):
                    let why = bad.why
                    say("task \(suite.name)/\(d.lastPathComponent) is invalid: \(why)")
                    results.append(EvalTaskResult(suite: suite.name, name: d.lastPathComponent, invalid: why, results: []))
                }
            }
        }
        guard !tasks.isEmpty else { say("FAIL: no valid tasks found in \(root.path)"); return false }
        do { try fm.createDirectory(at: outDir, withIntermediateDirectories: true) } catch {
            say("FAIL: can't create \(outDir.path): \(error.localizedDescription)"); return false
        }

        guard let setup = await SmokeLocalModel.install(model, gguf: gguf, say: say) else {
            await SmokeLocalModel.stop(model, key: LLMKey(serverID: LocalMacSource.serverID, modelID: "smoke-local"))
            return false
        }
        let key = setup.key
        let effort: String? = argument("--eval-effort") ?? (setup.efforts.contains("off") ? "off" : nil)
        let driver = SmokeChatDriver(chats: model.chatsModel)
        var deleted = 0
        say("\(tasks.count) task(s) × \(runs) run(s), effort \(effort ?? "default")")

        for task in tasks {
            var tr = EvalTaskResult(suite: task.suite, name: task.name, invalid: nil, results: [])
            for i in 1...runs {
                let r = await evalOne(task, driver: driver, key: key, effort: effort, keep: keep, deleted: &deleted, say: say)
                tr.results.append(r)
                say(String(format: "%@/%@ run %d/%d: %@ %.1f s, %d tool calls, %d errors%@", task.suite, task.name, i, runs,
                           r.passed ? "pass" : "FAIL", r.seconds, r.toolCalls, r.toolErrors,
                           r.passed ? "" : " (" + r.checks.filter { !$0.passed && !$0.soft }.map(\.name).joined(separator: "; ") + (r.timedOut ? "; timed out" : "") + ")"))
            }
            results.append(tr)
        }
        await SmokeLocalModel.stop(model, key: key)
        say("deleted \(deleted) chats")

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let now = Date()
        let file = EvalFile(model: URL(fileURLWithPath: gguf).lastPathComponent, date: ISO8601DateFormatter().string(from: now),
                            runs: runs, effort: effort ?? "default", tasks: results)
        let url = outDir.appendingPathComponent("\(stamp.string(from: now))-\(URL(fileURLWithPath: gguf).deletingPathExtension().lastPathComponent).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try enc.encode(file).write(to: url) } catch { say("FAIL: can't write \(url.path): \(error.localizedDescription)"); return false }
        printEvalTable(file)
        say("wrote \(url.path)")
        return true
    }

    private static func evalOne(_ task: EvalTask, driver: SmokeChatDriver, key: LLMKey, effort: String?, keep: Bool,
                                deleted: inout Int, say: (String) -> Void) async -> EvalRunResult {
        let fm = FileManager.default
        var res = EvalRunResult()
        let tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let project = fm.temporaryDirectory.appendingPathComponent("aistudio-eval-\(task.name)-\(tag)")
        let fixture = task.dir.appendingPathComponent("fixture")

        if fm.fileExists(atPath: fixture.path) { try? fm.copyItem(at: fixture, to: project) }
        else { try? fm.createDirectory(at: project, withIntermediateDirectories: true) }
        for rel in task.template {
            let u = project.appendingPathComponent(rel)
            if let t = try? String(contentsOf: u, encoding: .utf8) {
                try? t.replacingOccurrences(of: "{PROJECT}", with: project.path).write(to: u, atomically: true, encoding: .utf8)
            }
        }
        _ = await ShellRunner().run("git init -q && git add -A && git -c user.name=eval -c user.email=eval@example.com commit -q -m fixture", cwd: project)
        if task.trustProject {
            SmokeConfig.projectOnly = true
            MCPTrust().trust(project)
            HookTrust().trust(project)
        }

        // Steps.
        var allTurns: [ChatTurn] = []
        var lastStepTurns: [ChatTurn] = []
        var doc: ChatDocument?
        let t0 = Date()
        for (i, step) in task.steps.enumerated() {
            if doc == nil || step.newChat || i == 0 {
                doc = driver.openCodingChat(project: project, key: key, mode: task.mode, effort: effort)
            }
            let r = await driver.send(doc!, step.prompt, limit: step.timeLimit)
            allTurns += r.turns
            lastStepTurns = r.turns
            if r.timedOut { res.timedOut = true; break }
        }
        res.seconds = Date().timeIntervalSince(t0)

        // Metrics.
        let assistants = allTurns.filter { $0.role == .assistant && $0.notice == nil }
        res.assistantTurns = assistants.count
        res.toolNames = SmokeChatDriver.toolNames(allTurns)
        res.toolCalls = res.toolNames.count
        res.toolErrors = allTurns.filter { $0.role == .tool && $0.toolStatus == "failed" }.count
        res.promptTokens = assistants.reduce(0) { $0 + ($1.stats?.promptTokens ?? 0) }
        res.completionTokens = assistants.reduce(0) { $0 + ($1.stats?.completionTokens ?? 0) }
        res.error = allTurns.last?.error

        // Checks.
        let lastReply = SmokeChatDriver.reply(lastStepTurns)
        for c in task.checks {
            let (ok, note) = await evalCheck(c, project: project, fixture: fixture, reply: lastReply, toolNames: res.toolNames)
            res.checks.append(EvalCheckResult(name: c.title, passed: ok, soft: c.soft, note: note))
        }
        res.passed = !res.timedOut && !res.checks.contains { !$0.passed && !$0.soft }

        // Cleanup.
        deleted += driver.cleanup(deleteChats: true)
        MCPTrust().revoke(project)
        HookTrust().revoke(project)
        SmokeConfig.projectOnly = false
        if keep { say("kept \(project.path)") } else {
            let store = MemoryStore.project(project)
            if store.folder.path.contains("aistudio-eval-") { try? fm.removeItem(at: store.folder) }
            if project.path.contains("aistudio-eval-") { try? fm.removeItem(at: project) }
        }
        return res
    }

    private static func evalCheck(_ c: EvalCheck, project: URL, fixture: URL, reply: String, toolNames: [String]) async -> (Bool, String) {
        func read(_ rel: String) -> String? { try? String(contentsOf: project.appendingPathComponent(rel), encoding: .utf8) }
        switch c.kind {
        case .command(let cmd, let exit):
            let r = await ShellRunner().run(cmd, cwd: project, timeout: 300)
            let tail = String(r.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(160))
            return (r.status == exit && !r.timedOut, "status \(r.status)\(r.timedOut ? " (timed out)" : "")" + (tail.isEmpty ? "" : ": " + tail))
        case .fileContains(let f, let t):
            guard let s = read(f) else { return (false, "file missing") }
            return (s.contains(t), "")
        case .fileNotContains(let f, let t):
            guard let s = read(f) else { return (false, "file missing") }
            return (!s.contains(t), "")
        case .fileExists(let f, let want):
            let e = FileManager.default.fileExists(atPath: project.appendingPathComponent(f).path)
            return (e == want, e ? "exists" : "absent")
        case .unchanged(let f):
            let a = try? Data(contentsOf: project.appendingPathComponent(f))
            let b = try? Data(contentsOf: fixture.appendingPathComponent(f))
            return (a != nil && a == b, a == nil ? "file missing" : "")
        case .reply(let t):
            return (reply.lowercased().contains(t.lowercased()), "reply: " + String(reply.prefix(100)))
        case .tool(let n):
            return (toolNames.contains(n), "")
        case .noTool(let n):
            return (!toolNames.contains(n), "")
        }
    }

    // MARK: Table and compare

    private static func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
    private static func avg(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.reduce(0, +) / Double(xs.count) }

    private static func printEvalTable(_ f: EvalFile) {
        print("")
        print("[eval] model \(f.model), \(f.runs) run(s), effort \(f.effort)")
        print(pad("task", 30) + pad("passed", 8) + pad("avg s", 8) + pad("avg tools", 11) + pad("avg errs", 10) + pad("avg tokens", 12) + "failing checks")
        var full = 0, valid = 0, passedRuns = 0, totalRuns = 0
        for t in f.tasks {
            if let why = t.invalid { print(pad("\(t.suite)/\(t.name)", 30) + "invalid: \(why)"); continue }
            valid += 1
            let k = t.results.filter(\.passed).count
            passedRuns += k; totalRuns += t.results.count
            if k == t.results.count { full += 1 }
            var counts: [String: Int] = [:]
            for r in t.results { for c in r.checks where !c.passed && !c.soft { counts[c.name, default: 0] += 1 } }
            for r in t.results where r.timedOut { counts["timed out", default: 0] += 1 }
            let fails = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3)
                .map { "\($0.key) ×\($0.value)" }.joined(separator: "; ")
            print(pad("\(t.suite)/\(t.name)", 30) + pad("\(k)/\(t.results.count)", 8)
                  + pad(String(format: "%.0f", avg(t.results.map(\.seconds))), 8)
                  + pad(String(format: "%.1f", avg(t.results.map { Double($0.toolCalls) })), 11)
                  + pad(String(format: "%.1f", avg(t.results.map { Double($0.toolErrors) })), 10)
                  + pad(String(format: "%.0f", avg(t.results.map { Double($0.promptTokens + $0.completionTokens) })), 12)
                  + (fails.isEmpty ? "-" : fails))
        }
        let rate = totalRuns == 0 ? 0 : Double(passedRuns) * 100 / Double(totalRuns)
        print(String(format: "[eval] total: %d of %d tasks fully passing, pass rate %.0f%% (%d of %d runs)", full, valid, rate, passedRuns, totalRuns))
        fflush(stdout)
    }

    /// `--eval-compare a.json b.json`: prints the comparison; loads no model.
    static func runEvalCompare(_ a: String, _ b: String) -> Bool {
        func load(_ p: String) -> EvalFile? {
            let u = URL(fileURLWithPath: p, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            return (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(EvalFile.self, from: $0) }
        }
        guard let fa = load(a) else { print("[eval] FAIL: can't read \(a)"); return false }
        guard let fb = load(b) else { print("[eval] FAIL: can't read \(b)"); return false }
        func index(_ f: EvalFile) -> [String: EvalTaskResult] { Dictionary(f.tasks.map { ("\($0.suite)/\($0.name)", $0) }, uniquingKeysWith: { x, _ in x }) }
        let ia = index(fa), ib = index(fb)
        print("[eval] A: \(fa.model) (\(fa.date), \(fa.runs) runs)")
        print("[eval] B: \(fb.model) (\(fb.date), \(fb.runs) runs)")
        print(pad("task", 30) + pad("passed", 12) + pad("tool calls", 14) + pad("errors", 12) + pad("tokens", 18) + "seconds")
        func stat(_ t: EvalTaskResult?, _ f: (EvalRunResult) -> Double) -> Double? {
            guard let t, !t.results.isEmpty else { return nil }
            return avg(t.results.map(f))
        }
        func pair(_ x: Double?, _ y: Double?, _ fmt: String) -> String {
            let s: (Double?) -> String = { $0.map { String(format: fmt, $0) } ?? "-" }
            return "\(s(x))→\(s(y))"
        }
        func rate(_ t: EvalTaskResult?) -> Double? {
            guard let t, !t.results.isEmpty else { return nil }
            return Double(t.results.filter(\.passed).count) * 100 / Double(t.results.count)
        }
        var allA: [EvalRunResult] = [], allB: [EvalRunResult] = []
        for name in Set(ia.keys).union(ib.keys).sorted() {
            let x = ia[name], y = ib[name]
            allA += x?.results ?? []; allB += y?.results ?? []
            print(pad(name, 30) + pad(pair(rate(x), rate(y), "%.0f%%"), 12)
                  + pad(pair(stat(x) { Double($0.toolCalls) }, stat(y) { Double($0.toolCalls) }, "%.1f"), 14)
                  + pad(pair(stat(x) { Double($0.toolErrors) }, stat(y) { Double($0.toolErrors) }, "%.1f"), 12)
                  + pad(pair(stat(x) { Double($0.promptTokens + $0.completionTokens) }, stat(y) { Double($0.promptTokens + $0.completionTokens) }, "%.0f"), 18)
                  + pair(stat(x) { $0.seconds }, stat(y) { $0.seconds }, "%.0f"))
        }
        func tot(_ r: [EvalRunResult]) -> (Double?, Double?, Double?, Double?, Double?) {
            guard !r.isEmpty else { return (nil, nil, nil, nil, nil) }
            return (Double(r.filter(\.passed).count) * 100 / Double(r.count), avg(r.map { Double($0.toolCalls) }), avg(r.map { Double($0.toolErrors) }),
                    avg(r.map { Double($0.promptTokens + $0.completionTokens) }), avg(r.map(\.seconds)))
        }
        let ta = tot(allA), tb = tot(allB)
        print(pad("TOTAL", 30) + pad(pair(ta.0, tb.0, "%.0f%%"), 12) + pad(pair(ta.1, tb.1, "%.1f"), 14) + pad(pair(ta.2, tb.2, "%.1f"), 12)
              + pad(pair(ta.3, tb.3, "%.0f"), 18) + pair(ta.4, tb.4, "%.0f"))
        fflush(stdout)
        return true
    }
}
