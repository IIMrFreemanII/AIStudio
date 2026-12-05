import Foundation
import Testing
@testable import Agent

/// The short lines an agent chat shows under a step, on the status line and for a look group.
struct StepSummaryTests {
    private func result(_ name: String, _ args: String = "{}", _ text: String, status: String = "done", detail: String? = nil) -> String? {
        StepSummary.result(name: name, arguments: args, status: status, text: text, detail: detail)
    }

    // MARK: result

    @Test func runningDeniedAndFailed() {
        #expect(result("read_file", "", "", status: "running") == nil)
        #expect(result("run_command", "", "", status: "denied") == "Not allowed")
        #expect(result("edit_file", #"{"path":"a.swift"}"#, "\n\n old_string isn't in a.swift (it must match exactly)\nmore", status: "failed")
                == "old_string isn't in a.swift (it must match exactly)")
        let long = String(repeating: "x", count: 200)
        #expect(result("search", "{}", long, status: "failed") == String(repeating: "x", count: 120) + "…")
    }

    @Test func readFileCountsContentLines() {
        let text = "     1\timport Foundation\n     2\t\n     3\tstruct A {\twith tab }\n"
        #expect(result("read_file", #"{"path":"A.swift"}"#, text) == "3 lines")
        #expect(result("read_file", "{}", "     1\tonly\n") == "1 line")
        // The "more lines" note is not a content line.
        #expect(result("read_file", "{}", "  1999\ta\n  2000\tb\n… (50 more lines; use offset 2001)\n") == "2 lines")
        #expect(result("read_file", "{}", "(empty file)") == "0 lines")
        #expect(result("read_file", "{}", "Sources is a folder:\nA.swift\nB.swift") == nil)
    }

    @Test func writeFileCountsTheArgumentsLines() {
        #expect(result("write_file", #"{"path":"a.txt","content":"a\nb\nc\n"}"#, "Created a.txt (4 lines).") == "3 lines")
        #expect(result("write_file", #"{"path":"a.txt","content":"one"}"#, "Wrote a.txt (1 lines).") == "1 line")
        #expect(result("write_file", "not json", "Wrote a.txt (1 lines).") == nil)
    }

    @Test func editAndShownElsewhereGiveNothing() {
        #expect(result("edit_file", "{}", "Edited A.swift (+2 −1).") == nil)
        for name in ["todo_write", "ask_user", "exit_plan", "show_widget", "propose_session", "flow", "draft", "open_page"] {
            #expect(result(name, "{}", "Something happened.") == nil, "\(name)")
        }
    }

    @Test func listFilesCountsFilesAndTheMoreLine() {
        #expect(result("list_files", "{}", "Package.swift\nSources/A.swift\nSources/B.swift") == "3 files")
        #expect(result("list_files", "{}", "a\nb\n… 40 more") == "42 files")
        #expect(result("list_files", "{}", "(no files match)") == "No files")
    }

    @Test func searchCountsMatchesAndFiles() {
        let text = "Sources/A.swift:12:let x = 1\nSources/A.swift:20:x += 1\nSources/B.swift:3:var x"
        #expect(result("search", "{}", text) == "3 matches in 2 files")
        #expect(result("search", "{}", "Sources/A.swift:12:let x = 1") == "1 match in 1 file")
        #expect(result("search", "{}", "Sources/A.swift:1:a\nSources/B.swift:1:b\n… 5 more matches") == "7 matches in 2 files")
        // ripgrep leaves out the path when it searches one file.
        #expect(result("search", "{}", "12:let x = 1\n40:x += 1") == "2 matches")
        #expect(result("search", "{}", "(no matches)") == "No matches")
    }

    @Test func runCommandFindsTestSummaries() {
        let xctest = "Test Suite 'All tests' passed at 2026-12-05 10:00:00.000.\n\t Executed 12 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n"
        #expect(result("run_command", "{}", "exit status 0\n" + xctest) == "12 passed")
        let broken = "exit status 1\n\t Executed 12 tests, with 2 failures (0 unexpected) in 0.5 (0.6) seconds\n"
        #expect(result("run_command", "{}", broken, status: "failed") == "12 tests, 2 failures")
        let pytest = "exit status 1\n=========== 1 failed, 11 passed in 0.52s ===========\n"
        #expect(result("run_command", "{}", pytest, status: "failed") == "1 failed, 11 passed")
        #expect(result("run_command", "{}", "exit status 0\n3 passed in 0.01s") == "3 passed")
        let swiftTesting = "exit status 0\n✔ Test run with 24 tests in 6 suites passed after 0.031 seconds.\n"
        #expect(result("run_command", "{}", swiftTesting) == "24 passed")
        let swiftBroken = "exit status 1\n✘ Test run with 24 tests in 6 suites failed after 0.031 seconds with 2 issues.\n"
        #expect(result("run_command", "{}", swiftBroken, status: "failed") == "24 tests, 2 issues")
    }

    @Test func runCommandWithoutTestsGivesTheExitCodeOrNothing() {
        #expect(result("run_command", "{}", "exit status 0\n(no output)") == nil)
        #expect(result("run_command", "{}", "exit status 2\nboom") == "exit code 2")
        #expect(result("run_command", "{}", "exit status 1\nerror: boom", status: "failed") == "exit status 1")
        #expect(result("run_command", "{}", "Started job1 in the background.\n(no output yet)") == nil)
    }

    @Test func webToolsLines() {
        let search = "1. Swift\n   https://swift.org\n   A language\n\n2. Swift Testing\n   https://github.com/swiftlang/swift-testing"
        #expect(result("web_search", "{}", search) == "2 results")
        #expect(result("web_search", "{}", "1. Only\n   https://x.com") == "1 result")
        #expect(result("web_search", "{}", "No results for “zzz”.") == "No results")
        #expect(result("web_fetch", "{}", "URL: https://example.com/\n\nExample Domain\nThis domain is for examples.") == "Example Domain")
        #expect(result("web_fetch", "{}", "URL: https://example.com/\n\n") == nil)
    }

    @Test func taskCountsSubagentSteps() {
        #expect(result("task", "{}", "Report.", detail: "• Read A.swift\n• Search foo\n• Read B.swift") == "Done · 3 steps")
        #expect(result("task", "{}", "Report.", detail: "• Read A.swift") == "Done · 1 step")
        #expect(result("task", "{}", "Report.", detail: nil) == "Done")
        #expect(result("task", "{}", "Report.", detail: "no bullets here") == "Done")
    }

    @Test func otherToolsGiveTheFirstLineCut() {
        #expect(result("command_output", "{}", "job1: running (3 s)\n(no new output)") == "job1: running (3 s)")
        #expect(result("git_diff", "{}", "\n\n" + String(repeating: "y", count: 100)) == String(repeating: "y", count: 80) + "…")
        #expect(result("git_diff", "{}", "  \n") == nil)
    }

    // MARK: activity

    @Test func activityForFileTools() {
        func a(_ name: String, _ args: String) -> String { StepSummary.activity(name: name, arguments: args) }
        #expect(a("read_file", #"{"path":"Sources/Agent/Parser.swift"}"#) == "Reading Parser.swift")
        #expect(a("write_file", #"{"path":"/tmp/out/notes.md","content":""}"#) == "Writing notes.md")
        #expect(a("edit_file", #"{"path":"Parser.swift"}"#) == "Editing Parser.swift")
        #expect(a("list_files", #"{"path":"Sources/Agent/"}"#) == "Listing Agent")
        #expect(a("list_files", "{}") == "Listing files")
        #expect(a("search", #"{"pattern":"foo"}"#) == "Searching for “foo”")
        #expect(a("search", #"{"pattern":"\#(String(repeating: "p", count: 60))"}"#) == "Searching for “\(String(repeating: "p", count: 40))…”")
        #expect(a("read_file", "not json") == "Reading a file")
    }

    @Test func activityForCommandsWebAndOthers() {
        func a(_ name: String, _ args: String) -> String { StepSummary.activity(name: name, arguments: args) }
        #expect(a("run_command", #"{"command":"swift test\necho done"}"#) == "Running swift test")
        #expect(a("run_command", #"{"command":"\#(String(repeating: "c", count: 70))"}"#) == "Running " + String(repeating: "c", count: 50) + "…")
        #expect(a("web_search", #"{"query":"swift concurrency"}"#) == "Searching the web for “swift concurrency”")
        #expect(a("web_fetch", #"{"url":"https://example.com/a/b?q=1"}"#) == "Fetching example.com")
        #expect(a("open_page", #"{"url":"localhost:3000"}"#) == "Opening localhost:3000")
        #expect(a("open_page", #"{"url":"docs/index.html"}"#) == "Opening index.html")
        #expect(a("task", #"{"description":"Find the parser","prompt":"p"}"#) == "Running a subagent: Find the parser")
        #expect(a("code_graph", #"{"action":"hubs"}"#) == "Looking up the code graph")
        #expect(a("use_skill", #"{"name":"data-oriented"}"#) == "Loading the data-oriented skill")
        #expect(a("ask_user", "{}") == "Waiting for your answer")
        #expect(a("exit_plan", "{}") == "Waiting for you to approve the plan")
        #expect(a("stop_command", "{}") == "Running stop command")
        #expect(a("", "{}") == "Running a tool")
    }

    // MARK: lookGroup

    @Test func lookGroupSingularPluralAndMixed() {
        #expect(StepSummary.lookGroup(names: ["read_file"]) == "Read 1 file")
        #expect(StepSummary.lookGroup(names: ["read_file", "read_file", "search"]) == "Read 2 files, searched 1 pattern")
        #expect(StepSummary.lookGroup(names: ["list_files", "search", "search"]) == "Listed 1 folder, searched 2 patterns")
        #expect(StepSummary.lookGroup(names: ["web_fetch", "web_fetch", "open_page", "use_skill", "command_output"])
                == "Fetched 2 pages, opened 1 page, loaded 1 skill, checked 1 command output")
        #expect(StepSummary.lookGroup(names: []) == "")
    }

    @Test func lookGroupKeepsFirstAppearanceOrderAndSumsKinds() {
        #expect(StepSummary.lookGroup(names: ["search", "read_file", "search", "read_file", "read_file"])
                == "Searched 2 patterns, read 3 files")
    }

    @Test func lookGroupSpecialKinds() {
        #expect(StepSummary.lookGroup(names: ["code_graph"]) == "Queried the code graph")
        #expect(StepSummary.lookGroup(names: ["code_graph", "code_graph"]) == "Queried the code graph 2 times")
        #expect(StepSummary.lookGroup(names: ["web_search", "web_search", "web_search"]) == "Searched the web 3 times")
        #expect(StepSummary.lookGroup(names: ["web_search"]) == "Searched the web")
        #expect(StepSummary.lookGroup(names: ["read_terminal", "read_terminal"]) == "Read the terminal")
        #expect(StepSummary.lookGroup(names: ["list_sessions"]) == "Listed sessions")
        #expect(StepSummary.lookGroup(names: ["ui_apps", "ui_elements", "ui_screenshot"]) == "Looked at the screen 3 times")
        #expect(StepSummary.lookGroup(names: ["git_diff", "stop_command", "read_file"]) == "Ran 2 other tools, read 1 file")
        #expect(StepSummary.lookGroup(names: ["git_diff"]) == "Ran 1 other tool")
    }

    // MARK: tail

    @Test func tailKeepsTheLastLinesAndCountsHidden() {
        let r = StepSummary.tail("a\nb\nc\nd\n", lines: 2)
        #expect(r.lines == ["c", "d"] && r.hidden == 2)
    }

    @Test func tailSkipsTrailingEmptyLinesAndTrimsEnds() {
        let r = StepSummary.tail("a\nb  \t\n\n   \n\n", lines: 5)
        #expect(r.lines == ["a", "b"] && r.hidden == 0)
        let crlf = StepSummary.tail("a\r\nb\r\n", lines: 5)
        #expect(crlf.lines == ["a", "b"] && crlf.hidden == 0)
    }

    @Test func tailCountsEmptyLinesBeforeTheKeptOnesAsHidden() {
        let r = StepSummary.tail("x\n\n\ny   \n", lines: 1)
        #expect(r.lines == ["y"] && r.hidden == 3)
        let leading = StepSummary.tail("\n\na", lines: 3)
        #expect(leading.lines == ["a"] && leading.hidden == 2)
    }

    @Test func tailWithFewerLinesThanAskedAndEmptyInput() {
        let r = StepSummary.tail("a\n\nb", lines: 10)
        #expect(r.lines == ["a", "b"] && r.hidden == 0)
        #expect(StepSummary.tail("", lines: 3).lines.isEmpty && StepSummary.tail("", lines: 3).hidden == 0)
        let blank = StepSummary.tail("\n\n", lines: 3)
        #expect(blank.lines.isEmpty && blank.hidden == 2)
        let none = StepSummary.tail("a\nb", lines: 0)
        #expect(none.lines.isEmpty && none.hidden == 2)
    }
}
