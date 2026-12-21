import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Agent
import ChatKit
import Foundation
import MetalGraphicsAutomation
import UIControl

extension SmokeTest {
    /// `--smoke-ui-self` (no server): a coding chat's `ui_*` tools on AIStudio's own main window, through the app's
    /// automation as the agent calls them (no model, no permission needed): `ui_apps` says AIStudio is driven that
    /// way; `ui_elements` lists the window's controls; a click and typing inside the chat (the composer's Attach button,
    /// the focused composer) and ⌘H are refused; a click on the canvas selects a node's card; a screenshot comes from
    /// the window's own pixels. Then a second, isolated AIStudio serving an automation session is listed and driven
    /// through its socket.
    @MainActor static func runUISelf(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-ui-self] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            if cond { say("ok: \(what)") } else { say("FAIL: \(what)"); ok = false }
        }
        func settle(_ s: Double = 0.4) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func wait(_ seconds: Double, until done: @MainActor () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { await settle(0.1) }
            return done()
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-ui-self-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let router = model.chatsModel.uiAutomation else {
            say("FAIL: the app gives coding chats no automation router"); say("FAILED"); return false
        }
        let ctx = ToolContext(root: tmp)
        ctx.ui = UIDriver(filesFolder: tmp)
        ctx.automation = router
        let own = String(getpid())
        func run(_ tool: any AgentTool, _ args: [String: Any]) async -> (text: String, error: Bool, images: Int) {
            do {
                let out = try await tool.run(ToolArgs(args), ctx)
                return (out.text, out.isError, out.images.count)
            } catch let e as ToolError {
                return (e.message, true, 0)
            } catch {
                return ("\(error)", true, 0)
            }
        }

        // 1. AIStudio is listed as driven through its automation, and named by its pid it resolves.
        let apps = await run(UIAppsTool(), [:])
        check(apps.text.contains("driven through its own automation, except its chats"), "ui_apps says AIStudio is driven through its automation")
        let preview = try? UIClickTool().preview(ToolArgs(["app": own, "element": "e1"]), ctx)
        check(preview?.app != nil && preview?.appName?.contains("AIStudio") == true,
              "a click on AIStudio asks for AIStudio once, as for any app (\(preview?.app ?? "refused"))")

        // 2. A workflow tab in front: its canvas and its Sampler's card.
        let tab = model.newTab()
        defer { model.closeTab(tab.id) }
        _ = await wait(3) { model.workflowInFront && model.activeTabID == tab.id }
        await settle(0.8)
        let listed = await run(UIElementsTool(), ["app": own])
        say("ui_elements (first lines):\n" + listed.text.split(separator: "\n").prefix(40).joined(separator: "\n"))
        check(!listed.error && listed.text.contains(" window ") && listed.text.contains("button"), "ui_elements lists the main window's controls")
        let shot = await run(UIScreenshotTool(), ["app": own])
        check(!shot.error && shot.images == 1 && shot.text.contains("px"), "ui_screenshot takes the window's own pixels (\(shot.text.prefix(90)))")

        // 3. A click on the canvas: the Sampler's card, by a pixel of that screenshot.
        if let sampler = model.editorGraph.nodes.first(where: { $0.type == "Sampler" }),
           let card = ScreenAnchors.frame("graph-node:\(sampler.id)"), let view = EditorBridge.canvasView, let window = view.window,
           let size = Self.pixelSize(shot.text) {
            model.selection = []
            await settle(0.3)
            let local = view.convert(window.convertPoint(fromScreen: CGPoint(x: card.midX, y: card.maxY - 12)), from: nil)
            let y = view.isFlipped ? local.y : view.bounds.height - local.y
            let k = size.width / Double(view.bounds.width)
            let clicked = await run(UIClickTool(), ["app": own, "x": Double(local.x) * k, "y": Double(y) * k, "screenshot": false])
            let selected = await wait(2) { model.selection == [sampler.id] }
            check(!clicked.error && selected, "ui_click on the canvas selected the Sampler's card (\(clicked.text.prefix(160)); selection \(model.selection))")
        } else {
            check(false, "the new tab's Sampler card is on the canvas")
        }

        // 4. Inside a chat: the composer's Attach button, typing into the focused composer, and ⌘H are refused.
        let doc = model.chatsModel.newCodingChat(project: tmp)
        model.chatsModel.openChat(doc.id)
        _ = await wait(3) { model.activeChatID == doc.id }
        await settle(0.8)
        let found = await run(UIElementsTool(), ["app": own, "query": "Attach images"])
        let attach = found.text.split(separator: "\n").first { $0.contains("Attach images") }
            .flatMap { $0.split(separator: " ").first { $0.hasPrefix("e") && $0.dropFirst().allSatisfy(\.isNumber) } }
        if let attach {
            let refused = await run(UIClickTool(), ["app": own, "element": String(attach), "screenshot": false])
            check(refused.error && refused.text.contains("own ChatSurface"), "a click on the chat's Attach button is refused (\(refused.text.prefix(120)))")
        } else {
            check(false, "ui_elements finds the chat's Attach button (\(found.text.prefix(200)))")
        }
        // The user's click puts the focus in the composer (automation's own click, which refuses nothing).
        let editors = await AutomationHost.inProcess(["op": "inspect", "window": "main", "type": "TextEditor", "visible": true])
        if let composer = editors["elements"].array?.last?["id"] {
            _ = await AutomationHost.inProcess(["op": "act", "window": "main", "action": "click", "element": composer])
        }
        let focused = await AutomationHost.inProcess(["op": "inspect", "window": "main", "focused": true, "limit": 1])
        check(focused["elements"].array?.isEmpty == false, "the composer has the focus (\(focused["elements"].array?.first?["type"].string ?? "none"))")
        let typed = await run(UITypeTool(), ["app": own, "text": "hello", "screenshot": false])
        check(typed.error && typed.text.contains("own ChatSurface") && doc.draft.isEmpty,
              "typing into the chat's focused composer is refused (\(typed.text.prefix(120)))")
        let hide = await run(UIKeyTool(), ["app": own, "keys": "cmd+h", "screenshot": false])
        check(hide.error && !NSApp.isHidden, "⌘H (Hide) is refused (\(hide.text.prefix(120)))")
        if NSApp.isHidden { NSApp.unhide(nil) }
        model.chatsModel.deleteChat(doc.id)

        // 5. Another MetalGraphics app serving an automation session: a second AIStudio, isolated (its own preferences
        // suite and a throwaway library, as an MCP launch has), driven through its session's socket.
        let suite = "aistudio-smoke-ui-self-\(UUID().uuidString.prefix(8))"
        let child = Process()
        child.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        var env = ProcessInfo.processInfo.environment
        env["METALGRAPHICS_AUTOMATION_MODE"] = "live"
        env["METALGRAPHICS_AUTOMATION_TEMP"] = tmp.appendingPathComponent("copy").path
        env["METALGRAPHICS_DEFAULTS_SUITE"] = suite
        child.environment = env
        child.arguments = []
        try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("copy"), withIntermediateDirectories: true)
        defer {
            if child.isRunning { child.terminate() }
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        do { try child.run() } catch { check(false, "a second AIStudio starts (\(error.localizedDescription))") }
        let pid = child.processIdentifier
        let serving = await wait(40) {
            ctx.ui?.runningApps().contains { $0.pid == pid && !$0.windows.isEmpty } == true
                && router.driver(for: UIApp(name: "AIStudio", bundleID: nil, pid: pid), isSelf: false, accessibility: nil) != nil
        }
        check(serving, "a second AIStudio (pid \(pid)) shows a window and serves an automation session")
        if serving {
            await settle(1.5)
            let listedApps = await run(UIAppsTool(), [:])
            let copyLine = listedApps.text.split(separator: "\n").first { $0.contains("pid \(pid))") || $0.contains("pid \(pid),") }
            check(copyLine?.hasSuffix("a MetalGraphics app: driven through its automation") == true,
                  "ui_apps says the copy is driven through its automation (\(copyLine ?? "not listed"))")
            let copy = await run(UIElementsTool(), ["app": String(pid)])
            check(!copy.error && copy.text.contains(" window ") && copy.text.contains("button"),
                  "ui_elements lists the copy's controls through its session (\(copy.text.prefix(80)))")
            let row = copy.text.split(separator: "\n").first { $0.contains(" button ") }
            if let id = row?.split(separator: " ").first(where: { $0.hasPrefix("e") && $0.dropFirst().allSatisfy(\.isNumber) }) {
                let clicked = await run(UIClickTool(), ["app": String(pid), "element": String(id), "screenshot": false])
                check(!clicked.error, "ui_click on the copy's \(row.map { String($0.prefix(60)) } ?? "") goes through (\(clicked.text.prefix(120)))")
            } else {
                check(false, "the copy has a button to click")
            }
        }

        say(ok ? "PASSED" : "FAILED")
        return ok
    }

    /// "… 1280×800 px …" in a tool's answer.
    static func pixelSize(_ text: String) -> (width: Double, height: Double)? {
        guard let r = text.range(of: "[0-9]+×[0-9]+ px", options: .regularExpression) else { return nil }
        let parts = text[r].dropLast(3).split(separator: "×").compactMap { Double($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }
}
