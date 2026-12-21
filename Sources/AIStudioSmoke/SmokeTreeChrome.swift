import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGSurfaces

extension SmokeTest {
    /// The main window's tree chrome, driven through the library's automation input (`act` through
    /// `AutomationHost.inProcess`, a `LiveAutomation` of this process's windows, the backend a live MCP session's `act`
    /// runs on), not events posted to the app's queue:
    /// so it runs with the app in the background and the screen locked. The canvas's menus and their keys, the title bar, a card's and a wire's menus, F, the window's
    /// alert and the save picker; and that no system menu ever opens. Moved from `--smoke-chrome` (phase 6.5), which
    /// keeps `MGDesign`'s own floating menus, tooltips and popovers. Runs first, on the fresh launch's workflow, as
    /// `--smoke-chrome` did; leaves a blank workflow in front and the session's library as it found it.
    @MainActor
    static func checkTreeChrome(_ model: AppModel, check: (Bool, String) -> Void) async {
        func settle(_ s: Double = 0.35) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }
        var nativeMenus = 0
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                                              queue: .main) { note in
            // The menu bar tracks too when it's used; only context and pop-up menus count.
            MainActor.assumeIsolated {
                if let m = note.object as? NSMenu, m !== NSApp.mainMenu, m.supermenu == nil { nativeMenus += 1 }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let defaults = AppDefaults.shared
        let savedPanel = defaults.object(forKey: "sidebarPanel"), savedOpen = defaults.object(forKey: "sidebarOpen")
        defer {
            defaults.set(savedPanel, forKey: "sidebarPanel")
            defaults.set(savedOpen, forKey: "sidebarOpen")
        }
        defaults.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        defaults.set(true, forKey: "sidebarOpen")
        let saved = model.library.workflows.appendingPathComponent("Chrome Test.json")
        let sub = model.library.workflows.appendingPathComponent("Sub", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: saved)
            try? FileManager.default.removeItem(at: sub)
            model.reloadWorkflows()
        }
        _ = model.saveAs(model.active, name: "Chrome Test")
        model.reloadWorkflows()
        await settle(1.5)

        // MARK: automation's input

        // Through `AutomationHost.inProcess`, as the `ui_*` tools and the Studio agent act: its backend serves only its
        // own requests, so the commands of the checks after these settle as they did before it existed (MetalGraphics
        // #224; before it, every later command waited for the windows to go idle, three times slower in all).
        /// A request as the socket would answer it, its `changes` left out: the result, or `{"error": …}`.
        func automate(_ request: AutomationValue) async -> AutomationValue {
            var fields = request.object ?? [:]
            fields["changes"] = false
            return await AutomationHost.inProcess(.object(fields))
        }
        let listed = await automate(["op": "windows"])
        guard let main = listed["windows"].array?.first(where: { $0["scene"].string == "main" })?["id"].string,
              let view = EditorBridge.canvasView, let window = view.window else {
            return check(false, "the main window's tree is listed by automation (\(listed))")
        }
        /// `act` on the main window's tree; a failure is a failed check.
        @discardableResult
        func act(_ request: [String: AutomationValue], in id: String? = nil) async -> AutomationValue {
            var request = request
            request["op"] = "act"
            request["window"] = .string(id ?? main)
            let result = await automate(.object(request))
            if result["error"] != .null { check(false, "act \(request["action"]?.string ?? "") failed: \(result["error"])") }
            await settle()
            return result
        }
        /// A screen point (what `ScreenAnchors` and the bridge give) in the tree's points, from its top left.
        func tree(_ screen: CGPoint) -> AutomationValue {
            let local = view.convert(window.convertPoint(fromScreen: screen), from: nil)
            let y = view.isFlipped ? local.y : view.bounds.height - local.y
            return [.number(Double(local.x)), .number(Double(y))]
        }
        func bounds(_ type: String, _ label: String) async -> CGRect? {
            let found = await automate(["op": "inspect", "window": .string(main), "type": .string(type),
                                                        "label": .string(label)])
            guard let b = found["elements"].array?.first?["bounds"],
                  let x = b["x"].number, let y = b["y"].number, let w = b["width"].number, let h = b["height"].number
            else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> AutomationValue { [.number(Double(x)), .number(Double(y))] }
        func rightClick(_ p: AutomationValue) async { await act(["action": "click", "button": "right", "point": p]) }
        func click(_ p: AutomationValue) async { await act(["action": "click", "point": p]) }
        func key(_ name: String) async { await act(["action": "key", "key": .string(name)]) }
        /// The menus open over the window: its tree's menu items, in every window automation lists.
        func openMenuItems() async -> Int {
            var count = 0
            for w in (await automate(["op": "windows"]))["windows"].array ?? [] {
                guard let id = w["id"].string else { continue }
                count += Int((await automate(["op": "inspect", "window": .string(id), "type": "MenuItem"]))["total"].number ?? 0)
            }
            return count
        }
        let size = view.bounds.size

        // MARK: the canvas's menus and their keyboard

        guard let canvas = await bounds("NodeGraph", "Workflow") else { return check(false, "the graph canvas is in the tree") }
        let empty = point(canvas.maxX - 30, canvas.minY + 90)  // the top right: the minimap is at the bottom right
        /// ↓ Return: the menu's first item. On the canvas that is Add Node…, which shows the node search.
        func chooseFirst() async {
            await key("down")
            await key("return")
            await settle()
        }
        func closePalette() async {
            EditorBridge.current?.closePalette()
            await settle()
        }
        await rightClick(empty)
        check(await openMenuItems() > 0, "right-click on the canvas opens its menu (act, with the app in the background)")
        await chooseFirst()
        check(model.showPalette, "right-click on the canvas opens its menu; ↓ Return chooses Add Node…, the node search")
        await closePalette()
        await rightClick(empty)
        await key("escape")
        check(await openMenuItems() == 0, "Esc closes the menu")
        await chooseFirst()
        check(!model.showPalette, "Esc closes the menu: ↓ Return then chooses nothing")
        await closePalette()
        await rightClick(empty)
        await click(point(size.width / 2, size.height - 40))
        check(await openMenuItems() == 0, "a click outside closes the menu")
        await chooseFirst()
        check(!model.showPalette, "a click outside closes the menu: ↓ Return then chooses nothing")
        await closePalette()
        // A blank workflow beside the saved one, the saved one in front: what the alerts below close.
        let chrome = model.active
        _ = model.newTab()
        model.activate(chrome.id)
        await settle()

        // The viewer over the window keeps right-clicks from reaching the canvas under it.
        model.viewerResult = NodeResult(node: "save", kind: .image, image: nil, url: nil)
        await settle(0.5)
        await rightClick(empty)
        await chooseFirst()
        check(!model.showPalette, "the viewer covers the canvas: no menu opens through it")
        await closePalette()
        model.viewerResult = nil
        await settle(0.4)

        // MARK: the title bar

        let before = model.showResultsPane
        await act(["action": "click", "label": "Results", "type": "Button"])
        await settle(0.4)
        check(model.showResultsPane != before, "the title bar's Results button takes clicks")
        if model.showResultsPane != before {
            await act(["action": "click", "label": "Results", "type": "Button"])
            await settle(0.4)
        }

        // MARK: the graph: a card's and a wire's menus, and F

        if let card = await bounds("GraphNode", "Sampler"), let bridge = EditorBridge.current {
            let graph = model.editorGraph
            // The card's header: its menu's first item is Collapse Node.
            await rightClick(point(card.minX + 60, card.minY + 10))
            await chooseFirst()
            check(model.editorGraph["sampler"]?.isCollapsed == true, "right-click on a card opens its menu (Collapse Node)")
            model.activeUndoManager.undo()
            await settle()
            // The wire out of Empty Latent, just past its socket: Insert Reroute comes first.
            if let p = bridge.screenPoint(wireFrom: "latent", output: 0, past: 12) {
                await rightClick(tree(p))
                await chooseFirst()
                check(model.editorGraph.nodes.contains { $0.type == Graph.rerouteType },
                      "right-click on a wire opens its menu (Insert Reroute)")
                model.activeUndoManager.undo()
                await settle()
            } else {
                check(false, "the wire out of Empty Latent is on the canvas")
            }
            check(model.editorGraph == graph, "undo takes both back")
            // F frames the graph: a click on the empty canvas gives the canvas the keys.
            bridge.scrollAway()
            await settle()
            check(!bridge.levelInView, "(the graph scrolled out of view)")
            await click(empty)
            await key("f")
            await settle(0.5)
            check(bridge.levelInView, "F on the canvas frames the whole graph")
        } else {
            check(false, "the graph canvas and its default nodes are there")
        }
        defaults.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        await settle(0.5)

        // MARK: alerts

        guard let te = model.firstNode(ofType: "TextEncode") else { return check(false, "the workflow has a TextEncode") }
        model.setLiteral(.string("dirty"), node: te.id, input: "prompt", undoManager: model.activeUndoManager)
        let dirty = model.active
        TabCommands.close(dirty, model: model)
        await settle()
        let alert = model.windowAlerts.pending
        check(alert?.confirm == false && alert?.buttons.map(\.label) == ["Save", "Don't Save", "Cancel"],
              "closing a dirty tab asks Save / Don't Save / Cancel, in the window's tree")
        check(window.attachedSheet != nil, "the alert is a sheet on the window")
        // A right click at the window under its sheet: automation refuses it, as the sheet takes the window's input.
        let blocked = await automate(["op": "act", "window": .string(main), "action": "click",
                                                      "button": "right", "point": empty])
        await settle()
        let shut = await openMenuItems() == 0
        check(blocked["error"]["code"].string == "window_blocked" && shut,
              "context menus stay shut under an alert (\(blocked["error"]["code"].string ?? "no refusal"))")
        // Escape, to the alert: its Cancel. The sheet's tree when automation lists it, else the window's.
        let sheet = (await automate(["op": "windows"]))["windows"].array?
            .first { $0["id"].string != main && $0["visible"].bool != false }?["id"].string
        await act(["action": "key", "key": "escape"], in: sheet)
        await settle(0.5)
        check(model.windowAlerts.pending == nil && model.tabs.contains { $0.id == dirty.id }, "Esc cancels the alert and keeps the tab")
        await settle(0.5)
        TabCommands.close(dirty, model: model)
        await settle()
        check(model.windowAlerts.press("Don't Save"), "the alert asks again, with Don't Save")
        await settle()
        check(!model.tabs.contains { $0.id == dirty.id }, "Don't Save closes the tab")
        // That left only the blank workflow, so the welcome page is in front. Bring the blank workflow forward, as the
        // page's New Workflow › Blank does, for the checks after this one.
        check(model.welcomeInFront, "closing the last real workflow shows the welcome page")
        model.showBlankWorkflow()
        await settle(0.5)
        check(model.workflowInFront && !model.welcomeInFront, "New Workflow › Blank brings the blank workflow forward")

        // MARK: the save picker

        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        var picked: URL?
        model.chooseFile(title: "Save Workflow", roots: [FilePickerRoot(title: "Workflows", url: model.library.workflows)],
                         mode: .save(name: "Picked Name", type: .json), startIn: sub, finder: { nil },
                         onChoose: { picked = $0.first })
        await settle(0.6)
        check(FilePickerBridge.shared.isShown && window.attachedSheet != nil, "Save As shows the in-app picker, a sheet on the window")
        // Return in its name field: Save.
        FilePickerBridge.shared.pressCommit()
        await settle()
        check(picked?.standardizedFileURL.path == sub.appendingPathComponent("Picked Name.json").standardizedFileURL.path,
              "Save saves into the folder it opened in (\(picked?.path ?? "nothing"))")
        check(!FilePickerBridge.shared.isShown, "the picker closes")

        model.selection = []
        model.selectedGroup = nil
        check(nativeMenus == 0, "no system context or pop-up menu opened (\(nativeMenus))")
    }
}
