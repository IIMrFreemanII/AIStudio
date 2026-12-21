import AIStudioAppCore
import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MGChat
import MGSurfaces

extension SmokeTest {
    /// `--smoke-metalgraphics`' side panel checks (docs/metalgraphics-migration-plan.md, phase 5.5), with no server: a
    /// coding chat in a git repository the check makes, every `side.*`, `files.*`, `changes.*`, `plans.inspect`,
    /// `web.*`, `terminal.inspect` and `code.*` command, the anchors the Studio agent aims at, and the chat's sheets.
    /// Commit and Create Pull Request are checked only where they refuse. The chat and the repository go at the end.
    static func checkSidePanel(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?
    ) async {
        guard ChatBridge.current != nil else { return check(false, "the window has a chat bridge") }
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appendingPathComponent("smoke-side-\(UUID().uuidString.prefix(8))")
            .standardizedFileURL.resolvingSymlinksInPath()
        try? fm.createDirectory(at: repo.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
        try? "let a = 1\nlet b = 2\nlet c = 3\n".write(to: repo.appendingPathComponent("Sources/App/main.swift"), atomically: true, encoding: .utf8)
        try? "# Side\n\nA **project**.\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try? "<html><head><title>Side page</title></head><body>One</body></html>".write(to: repo.appendingPathComponent("one.html"), atomically: true, encoding: .utf8)
        try? "<html><head><title>Second page</title></head><body>Two</body></html>".write(to: repo.appendingPathComponent("two.html"), atomically: true, encoding: .utf8)
        _ = await ShellRunner().run("git init -q -b main && git config user.email smoke@test && git config user.name Smoke"
                                    + " && git add -A && git commit -qm init", cwd: repo)
        let front = model.activeChatID
        let before = Set(model.chatsModel.chats.map(\.id))
        defer {
            for id in model.chatsModel.chats.map(\.id) where !before.contains(id) {
                if let doc = model.chatsModel.chats.first(where: { $0.id == id }) { model.chatsModel.closeTerminals(doc) }
                model.chatsModel.deleteChat(id)
            }
            ChatBridge.current?.places()
            model.activeChatID = front
            try? fm.removeItem(at: repo)
        }
        func refuses(_ name: String, _ arguments: AutomationValue, _ code: String) async -> Bool {
            do { _ = try await AIStudioAutomation.commands[name]!(arguments); return false } catch {
                return (error as? AutomationError)?.code == code
            }
        }
        func waitAnchors(_ names: [String]) async -> Bool {
            for _ in 0..<40 {
                if names.allSatisfy({ ScreenAnchors.frame($0) != nil }) { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }

        guard await run("chat.new", ["kind": "coding", "project": .string(repo.path)]) != nil,
              let doc = model.chatsModel.chats.first(where: { !before.contains($0.id) }) else {
            return check(false, "chat.new starts a coding chat")
        }
        let id = AutomationValue.string(doc.id.uuidString)

        // The panel and its rail.
        guard let side = await run("side.inspect", ["id": id]) else { return }
        check(side["pane"].string == "files" && side["rail"].array?.count == 5, "a new coding chat shows the side panel on Files, with five panes on the rail")
        check(await waitAnchors(["side-panel", "side-rail", "side-tab:changes", "side-panel-toggle"]), "the panel and the rail are named for the Studio agent")
        _ = await run("side.show", ["id": id, "pane": "plans"])
        check(doc.sidePanel == .plans, "side.show shows a pane")
        _ = await run("side.show", ["id": id, "pane": "plans", "toggle": true])
        check(doc.sidePanel == nil, "side.show with toggle on the shown pane hides the panel (View ▸ Hide Plans)")
        let hidden = await run("side.inspect", ["id": id])
        check(hidden?["pane"].string == "" && ScreenAnchors.frame("side-panel") == nil, "hidden: no pane, the rail stays")
        _ = await run("side.show", ["id": id, "pane": "files"])
        let widths = AppDefaults.shared.string(forKey: SidePanelWidths.key)
        let wide = await run("side.width", ["id": id, "width": 520])
        check(wide?["width"].number == 520 && SidePanelWidths.width(.files) == 520, "side.width sets the pane's width")
        if let widths { AppDefaults.shared.set(widths, forKey: SidePanelWidths.key) } else { AppDefaults.shared.removeObject(forKey: SidePanelWidths.key) }
        check(await refuses("side.show", ["id": id, "pane": "flow"], "invalid_state"), "side.show refuses the Flow pane with no run")

        // Files and the editor.
        let revealed = await run("files.reveal", ["id": id, "path": "Sources/App"])
        let rows = revealed?["detail"]["rows"].array ?? []
        check(rows.contains { $0["path"].string == "Sources/App" && $0["selected"].bool == true },
              "files.reveal opens the folders and selects the row (\(rows.map { $0["path"].string ?? "" }))")
        check(await waitAnchors(["file-row:Sources/App"]), "the row is named for the Studio agent")
        let opened = await run("files.open", ["id": id, "path": "README.md"])
        check(opened?["editor"]["preview"]["kind"].string == "markdown" && opened?["editor"]["tabs"].array?.first?["transient"].bool == true,
              "files.open shows the file as a transient tab, rendered")
        let source = await run("files.preview", ["id": id, "markdown": "source"])
        check(source?["preview"]["source"].bool == true, "files.preview shows a Markdown file's source")
        let expanded = await run("files.preview", ["id": id, "expanded": true])
        let expandedShown = await waitAnchors(["file-editor-expanded"])
        check(expanded?["expanded"].bool == true && expandedShown, "files.preview expands the editor in place of the chat")
        _ = await run("files.preview", ["id": id, "expanded": false, "markdown": "rendered"])
        check(await refuses("files.open", ["id": id, "path": "nope.swift"], "not_found"), "files.open refuses a file that isn't there")

        // The code editor.
        let code = await run("code.open", ["id": id, "path": "Sources/App/main.swift", "line": 2])
        check(code?["path"].string == "Sources/App/main.swift" && code?["selection"]["firstLine"].number == 2 && code?["editable"].bool == true,
              "code.open opens the file at its line, editable (\(code?["path"] ?? .null), \(code?["selection"] ?? .null), \(code?["editable"] ?? .null))")
        check(await waitAnchors(["file-tab:Sources/App/main.swift", "files-expand", "files-widen"]), "the tab strip shows the tab, Widen and Expand")
        let edited = await run("code.edit", ["id": id, "insert": "// smoke\n", "line": 1, "column": 1])
        // (The editor isn't the first responder here, so AppKit ends editing at once, which saves.)
        check(edited?["text"].string?.hasPrefix("// smoke\nlet a = 1") == true && edited?["canUndo"].bool == true,
              "code.edit types into the file, one undo step (dirty \(edited?["dirty"].bool ?? false), undo \(edited?["canUndo"].bool ?? false), \(edited?["text"].string?.prefix(30) ?? "-"))")
        let saved = await run("code.save", ["id": id])
        let disk = (try? String(contentsOf: repo.appendingPathComponent("Sources/App/main.swift"), encoding: .utf8)) ?? ""
        check(saved?["state"].string == "clean" && disk.hasPrefix("// smoke\n"), "code.save writes it (\(saved?["state"].string ?? "-"), \(disk.prefix(20)))")
        check(await refuses("code.edit", ["id": id, "find": "nowhere", "replace": "x"], "not_found"), "code.edit refuses text that isn't there")
        // Edit ▸ Reply with Selection (⌘L), the header's Reply: the selected line into the quote bar.
        _ = await run("code.open", ["id": id, "path": "Sources/App/main.swift", "line": 3])
        if let r = await run("code.reply", .object([:])) {
            check(r["replyTo"]["path"].string == "Sources/App/main.swift" && r["replyTo"]["startLine"].number == 3
                  && r["replyTo"]["text"].string == "let b = 2",
                  "code.reply quotes the code editor's selected line (\(r["replyTo"]))")
            check(r["composer"]["quote"].string == "let b = 2", "the composer shows the quote (\(r["composer"]["quote"]))")
        }
        doc.replyTo = nil
        _ = await run("side.show", ["id": id, "pane": "plans"])
        check(await refuses("code.reply", .object([:]), "invalid_state"), "code.reply refuses with the editor off screen")
        _ = await run("side.show", ["id": id, "pane": "files"])
        let whole = await run("code.inspect", ["id": id, "text": true])
        check(whole?["text"].string == disk && whole?["language"].string == "swift", "code.inspect reads the file whole, highlighted as Swift")

        // Changes.
        await model.chatsModel.refreshGit(doc)
        let changes = await run("changes.diff", ["id": id, "path": "Sources/App/main.swift"])
        check(changes?["rows"].array?.contains { $0["path"].string == "Sources/App/main.swift" && $0["letter"].string == "M" } == true
              && changes?["diff"]["state"].string == "lines" && changes?["diff"]["text"].string?.contains("+// smoke") == true,
              "changes.diff shows the changed file's diff (\(changes?["rows"] ?? .null), \(changes?["diff"] ?? .null))")
        check(await waitAnchors(["change-row:Sources/App/main.swift"]), "the change's row is named")
        let inspected = await run("changes.inspect", ["id": id])
        check(inspected?["commit"]["shown"].bool == true && inspected?["commit"]["enabled"].bool == false, "the commit box waits for a message")
        if let bridge = ChatBridge.current {
            check(!bridge.perform(.invoke(doc.id.uuidString, "side/changes:commit")), "Commit refuses with no message")
            check(!bridge.perform(.invoke(doc.id.uuidString, "side/pr:create")), "Create Pull Request refuses on the base branch with no remote")
        }

        // Plans.
        doc.transcript.append(ChatTurn(role: .user, text: "Plan it"))
        doc.transcript.append(ChatTurn(role: .assistant, text: "", toolCalls: [
            ToolCall(id: "side-plan", name: "exit_plan", arguments: ##"{"plan":"# Side plan\n\n1. Do it"}"##)]))
        _ = await run("side.show", ["id": id, "pane": "plans"])
        let plans = await run("plans.inspect", ["id": id, "select": "side-plan"])
        check(plans?["count"].number == 1 && plans?["selected"].string == "side-plan" && plans?["markdown"].string?.hasPrefix("# Side plan") == true,
              "plans.inspect lists the plan and shows it")
        check(await waitAnchors(["side-plan:side-plan"]), "the plan's row is named")

        // The browser: local files only.
        let one = await run("web.open", ["id": id, "url": .string(repo.appendingPathComponent("one.html").absoluteString)])
        let webShown = await waitAnchors(["web-pane", "web-address"])
        check(one?["title"].string == "Side page" && webShown, "web.open loads a page in the Browser tab")
        let two = await run("web.open", ["id": id, "url": .string(repo.appendingPathComponent("two.html").absoluteString)])
        check(two?["title"].string == "Second page" && two?["canBack"].bool == true, "a second page can go back")
        let back = await run("web.back", ["id": id])
        check(back?["title"].string == "Side page" && back?["canForward"].bool == true, "web.back goes back")
        let forward = await run("web.forward", ["id": id])
        check(forward?["title"].string == "Second page", "web.forward goes forward")
        let reloaded = await run("web.reload", ["id": id])
        check(reloaded?["title"].string == "Second page" && reloaded?["loading"].bool == false, "web.reload loads it again")
        check(await refuses("web.open", ["id": id, "url": "not an address"], "invalid_state"), "web.open refuses what isn't an address")
        model.chatsModel.closeWebPage(doc)

        // The terminal: read only.
        _ = await run("side.show", ["id": id, "pane": "terminal"])
        let terminal = await run("terminal.inspect", ["id": id])
        check(terminal?["terminals"].array?.count == 1 && terminal?["shown"].bool == true, "the Terminal tab opens a terminal; terminal.inspect reads it")
        check(await waitAnchors(["terminal-pane", "terminal-new", "terminal-tab:1"]), "the terminal's controls are named")
        model.chatsModel.closeTerminals(doc)

        // The chat's sheets, drawn by the window's tree.
        let sheets = ChatSheetsModel.shared
        doc.memoryPaneOpen = true
        try? await Task.sleep(for: .milliseconds(200))
        check(sheets.memoryShown && sheets.chat == doc.id.uuidString, "/memory shows the Memory sheet")
        sheets.memoryShown = false
        try? await Task.sleep(for: .milliseconds(200))
        check(!doc.memoryPaneOpen, "closing the sheet clears its chat's flag")
        doc.schedulePaneOpen = true
        try? await Task.sleep(for: .milliseconds(200))
        check(sheets.scheduleShown && sheets.scheduleTitle == doc.title, "/schedule shows the Scheduled Prompts sheet")
        doc.schedulePaneOpen = false
        try? await Task.sleep(for: .milliseconds(200))
        check(!sheets.scheduleShown, "and it goes with its flag")
        doc.prSheet = PRDraft(base: "main")
        try? await Task.sleep(for: .milliseconds(200))
        check(sheets.prShown && sheets.prBase.text == "main" && !sheets.prCanCreate, "a PR draft shows Create Pull Request, which waits for a title")
        doc.prSheet = nil
        try? await Task.sleep(for: .milliseconds(200))
        check(!sheets.prShown, "and it goes with the draft")
    }
}
