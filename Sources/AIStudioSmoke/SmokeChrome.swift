import AIStudioAppCore
import AppKit
import GraphRuntime
import AIStudioLibrary
import MGDesign
import SwiftUI

/// `--smoke-chrome` (no model needed; a throwaway library): the design-system chrome driven with real events posted
/// to the app's queue — context menus and their keyboard, a pop-up picker, the title bar, alerts, the save picker,
/// tooltips and the text edit menu — and that no system menu ever opens.
@MainActor
enum SmokeChrome {
    static func run(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke] \(s)"); fflush(stdout) }
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            say((ok ? "✓ " : "✗ ") + what)
            if !ok { failures.append(what) }
        }
        func settle(_ s: Double = 0.35) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        var nativeMenus = 0
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                                              queue: .main) { note in
            // The menu bar tracks too when it's used; only context and pop-up menus count.
            if let m = note.object as? NSMenu, m !== NSApp.mainMenu, m.supermenu == nil { nativeMenus += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        AppDefaults.shared.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        AppDefaults.shared.set(true, forKey: "sidebarOpen")
        _ = model.saveAs(model.active, name: "Chrome Test")
        model.reloadWorkflows()
        await settle(1.5)
        guard let window = NSApp.windows.first(where: { !($0 is MGFloatingPanel) && $0.isVisible && $0.frame.width >= 900 }) else {
            say("no main window"); return false
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        await settle(0.6)
        say("window \(Int(window.frame.width))×\(Int(window.frame.height)), active \(NSApp.isActive)")

        // MARK: events

        func post(_ type: NSEvent.EventType, _ screen: CGPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            let p = window.convertPoint(fromScreen: screen)
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        func click(_ p: CGPoint, clicks: Int = 1) async {
            post(.leftMouseDown, p, clicks: clicks); post(.leftMouseUp, p, clicks: clicks); await settle()
        }
        func rightClick(_ p: CGPoint) async { post(.rightMouseDown, p); post(.rightMouseUp, p); await settle() }
        func key(_ code: UInt16, _ chars: String) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                            isARepeat: false, keyCode: code) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
            await settle(0.25)
        }
        func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        var menuTitles: [String] { MGFloating.shared.menu?.root.items.map(\.title) ?? [] }

        // MARK: the canvas's menus and their keyboard (MetalGraphics; the sidebar's panels are too)

        guard let canvasFrame = MGTestAnchors.frame("graph-canvas") else { say("no graph canvas"); return false }
        let empty = CGPoint(x: canvasFrame.maxX - 30, y: canvasFrame.maxY - 90)
        /// ↓ Return: the menu's first item. On the canvas that is Add Node…, which shows the node search.
        func chooseFirst() async {
            await key(125, "\u{F701}")
            await key(36, "\r")
            await settle()
        }
        func closePalette() async {
            EditorBridge.current?.closePalette()
            await settle()
        }
        await rightClick(empty)
        await chooseFirst()
        check(model.showPalette, "right-click on the canvas opens its menu; ↓ Return chooses Add Node…, the node search")
        await closePalette()
        await rightClick(empty)
        await key(53, "\u{1B}")
        await chooseFirst()
        check(!model.showPalette, "Esc closes the menu")
        await closePalette()
        await rightClick(empty)
        await click(CGPoint(x: window.frame.midX, y: window.frame.minY + 40))
        await chooseFirst()
        check(!model.showPalette, "a click outside closes the menu")
        await closePalette()
        // A blank workflow beside the saved one, the saved one in front: what the alerts below close.
        let chrome = model.active
        _ = model.newTab()
        model.activate(chrome.id)
        await settle()

        // A SwiftUI overlay on top (the viewer) keeps right-clicks from reaching the canvas under it.
        model.viewerResult = NodeResult(node: "save", kind: .image, image: nil, url: nil)
        await settle(0.5)
        await rightClick(empty)
        await chooseFirst()
        check(!model.showPalette, "the viewer covers the canvas: no menu opens through it")
        await closePalette()
        MGFloating.shared.closeAll()
        model.viewerResult = nil
        await settle(0.4)

        // MARK: the title bar

        if let results = MGTestAnchors.frame("results-button") {
            let before = model.showResultsPane
            await click(center(results))
            await settle(0.4)
            check(model.showResultsPane != before, "the title bar's Results button takes clicks")
            if model.showResultsPane != before { await click(center(results)); await settle(0.4) }
        } else {
            check(false, "the Results button is in the title bar")
        }

        // MARK: the graph: a card's and a wire's menus, and F

        if let canvas = MGTestAnchors.frame("graph-canvas"), let card = MGTestAnchors.frame("graph-node:sampler"),
           let bridge = EditorBridge.current {
            let before = model.editorGraph
            // The card's header: its menu's first item is Collapse Node.
            await rightClick(CGPoint(x: card.minX + 60, y: card.maxY - 10))
            await key(125, "\u{F701}")
            await key(36, "\r")
            await settle()
            check(model.editorGraph["sampler"]?.isCollapsed == true, "right-click on a card opens its menu (Collapse Node)")
            model.activeUndoManager.undo()
            await settle()
            // The wire out of Empty Latent, just past its socket: Insert Reroute comes first.
            if let p = bridge.screenPoint(wireFrom: "latent", output: 0, past: 12) {
                await rightClick(p)
                await key(125, "\u{F701}")
                await key(36, "\r")
                await settle()
                check(model.editorGraph.nodes.contains { $0.type == Graph.rerouteType },
                      "right-click on a wire opens its menu (Insert Reroute)")
                model.activeUndoManager.undo()
                await settle()
            }
            check(model.editorGraph == before, "undo takes both back")
            // F frames the graph: a click on the empty canvas gives the canvas the keys.
            bridge.scrollAway()
            await settle()
            check(!bridge.levelInView, "(the graph scrolled out of view)")
            await click(CGPoint(x: canvas.maxX - 30, y: canvas.maxY - 90))
            await key(3, "f")
            await settle(0.5)
            check(bridge.levelInView, "F on the canvas frames the whole graph")
            // The canvas has the keyboard now: give it back to the window, as the checks below expect.
            window.makeFirstResponder(nil)
        } else {
            check(false, "the graph canvas and its default nodes are there")
        }

        // MARK: a pop-up picker: a Load Mask node's channel, in the inspector

        let savedGraph = model.active.graph
        model.addNode(type: "LoadMask", at: GraphPoint(x: 40, y: 380), undoManager: nil)
        model.selection = ["loadmask"]
        await settle(0.8)
        if let picker = MGTestAnchors.frame("inspector-choice:channel") {
            await click(center(picker))
            check(menuTitles == ["luminance", "alpha", "red"]
                  && MGFloating.shared.menu?.root.items.first?.checked == true, "the picker opens its options with the value checked")
            await key(125, "\u{F701}"); await key(125, "\u{F701}"); await key(36, "\r")
            check(!MGFloating.shared.isMenuOpen, "Return picks an option and closes the menu")
            await click(center(picker))
            check(MGFloating.shared.menu?.root.items.first(where: \.checked)?.title == "alpha", "the picker now shows alpha")
            await key(53, "\u{1B}")
        } else {
            check(false, "the inspector's channel picker is on screen")
        }
        model.selection = []
        model.active.graph = savedGraph
        AppDefaults.shared.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        await settle(0.5)

        // MARK: alerts

        guard let te = model.firstNode(ofType: "TextEncode") else { say("no TextEncode"); return false }
        model.setLiteral(.string("dirty"), node: te.id, input: "prompt", undoManager: model.activeUndoManager)
        let dirty = model.active
        TabCommands.close(dirty, model: model)
        await settle()
        let alert = model.presenter.top
        check(alert?.kind == .alert && alert?.actions.map(\.label) == ["Save", "Don't Save", "Cancel"],
              "closing a dirty tab asks Save / Don't Save / Cancel")
        await rightClick(empty)
        check(!MGFloating.shared.isMenuOpen, "context menus stay shut under an alert")
        await key(53, "\u{1B}")
        await settle()
        check(model.presenter.top == nil && model.tabs.contains { $0.id == dirty.id }, "Esc cancels the alert and keeps the tab")
        TabCommands.close(dirty, model: model)
        await settle()
        if let top = model.presenter.top, let dont = top.actions.first(where: { $0.label == "Don't Save" }) {
            model.presenter.choose(dont, in: top.id)
        }
        await settle()
        check(!model.tabs.contains { $0.id == dirty.id }, "Don't Save closes the tab")
        // That left only the blank workflow, so the welcome page is in front (since #165). The steps below click the
        // window (one landed on a Recent Generations tile and opened the full-window viewer over everything) and
        // need the inspector: bring the blank workflow forward, as the page's New Workflow › Blank does.
        check(model.welcomeInFront, "closing the last real workflow shows the welcome page")
        model.showBlankWorkflow()
        await settle(0.5)
        check(model.workflowInFront && !model.welcomeInFront, "New Workflow › Blank brings the blank workflow forward")

        // MARK: the save picker

        let sub = model.library.workflows.appendingPathComponent("Sub", isDirectory: true)
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        var saved: URL?
        model.presenter.chooseFile(title: "Save Workflow", roots: [MGFileRoot(title: "Workflows", url: model.library.workflows)],
                                   mode: .save(name: "Picked Name", type: .json), startIn: sub, finder: { nil },
                                   onChoose: { saved = $0.first })
        await settle(0.6)
        check(model.presenter.top?.id == "file-picker", "Save As shows the in-app picker")
        await key(36, "\r")
        await settle()
        check(saved?.standardizedFileURL.path == sub.appendingPathComponent("Picked Name.json").standardizedFileURL.path,
              "Return saves into the folder it opened in (\(saved?.path ?? "nothing"))")
        check(model.presenter.top == nil, "the picker closes")

        // MARK: tooltips

        MGFloating.shared.tooltip.enter(UUID(), text: "Queue the current workflow (⌘↩)", window: window)
        await settle(1.1)
        if NSApp.isActive {
            check(MGFloating.shared.tooltip.shownText == "Queue the current workflow (⌘↩)", "a tooltip shows after the delay")
            post(.leftMouseDown, CGPoint(x: window.frame.midX, y: window.frame.minY + 40))
            post(.leftMouseUp, CGPoint(x: window.frame.midX, y: window.frame.minY + 40))
            await settle()
            check(!MGFloating.shared.tooltip.isShown, "a click hides it")
        } else {
            say("– tooltip check skipped: the app is in the background")
        }

        // MARK: the text edit menu

        model.selection = []
        model.selectedGroup = nil
        MGFloating.shared.closeAll()
        await settle(0.6)

        if let field = MGTestAnchors.frame("inspector-name") {
            let pb = NSPasteboard.general
            let savedItems = pb.pasteboardItems?.map { item -> [NSPasteboard.PasteboardType: Data] in
                Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
            } ?? []
            await rightClick(center(field))
            if !MGFloating.shared.isMenuOpen {
                await settle(0.5)
                say("edit menu not open: open now \(MGFloating.shared.isMenuOpen), last close “\(MGFloating.shared.lastCloseReason)”, responder \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"), target \(MGTestAnchors.frame("inspector-name").map { "\($0)" } ?? "gone")")
            }
            check(menuTitles.contains("Select All") && menuTitles.contains("Paste"), "right-click in a text field opens the edit menu")
            if let session = MGFloating.shared.menu, let i = session.root.visible.firstIndex(where: { $0.title == "Select All" }) {
                session.activate(session.root, i)
                await settle()
                await rightClick(center(field))
                if let s2 = MGFloating.shared.menu, let c = s2.root.visible.firstIndex(where: { $0.title == "Copy" }) {
                    check(s2.root.visible[c].enabled, "Copy is enabled once the text is selected")
                    s2.activate(s2.root, c)
                    await settle()
                }
                // (The clipboard's contents aren't printed: they're restored below and may be the user's.)
                check(pb.string(forType: .string) == model.active.name, "Select All then Copy copies the field")
            }
            MGFloating.shared.closeAll()
            pb.clearContents()
            pb.writeObjects(savedItems.map { d in
                let item = NSPasteboardItem()
                for (t, data) in d { item.setData(data, forType: t) }
                return item
            })
        } else {
            check(false, "the inspector's name field is on screen")
        }

        // MARK: a pop-up menu inside a popover (the 3D object's Make 3D… and Adjust… popovers)

        // A pop-up button in a popover opens its menu from the popover's panel. Before, that closed (and forgot) the
        // popover, the menu brought its panel back untracked, and Esc no longer closed it.
        let anchorRect = CGRect(x: window.frame.midX - 40, y: window.frame.midY, width: 80, height: 24)
        func popoverWithMenu() async -> MGFloatingPanel? {
            MGFloating.shared.openPopover(Text("Popover").padding(), size: CGSize(width: 240, height: 140), below: anchorRect,
                                          in: window) {}
            await settle()
            guard let panel = MGFloating.shared.popover?.panel else { return nil }
            let inside = CGRect(x: panel.surfaceFrame.minX + 20, y: panel.surfaceFrame.maxY - 60, width: 100, height: 22)
            MGFloating.shared.openMenu([.button("2K") {}, .button("4K") {}], below: inside, in: panel)
            await settle()
            return panel
        }
        if let panel = await popoverWithMenu() {
            check(MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen && panel.isVisible,
                  "a menu opened from a popover leaves the popover open under it")
            await key(53, "\u{1B}")
            check(!MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen && panel.isVisible,
                  "Esc closes the menu, the popover stays")
            await key(53, "\u{1B}")
            check(!MGFloating.shared.isPopoverOpen && !panel.isVisible, "a second Esc closes the popover")
        } else {
            check(false, "the test popover opened")
        }
        if let panel = await popoverWithMenu() {
            await key(125, "\u{F701}")
            await key(125, "\u{F701}")
            await key(36, "\r")
            check(MGFloating.shared.isPopoverOpen && panel.isVisible, "choosing in the menu keeps the popover")
            _ = await popoverWithMenu()
            if let p = MGFloating.shared.popover?.panel {
                await click(CGPoint(x: p.surfaceFrame.midX, y: p.surfaceFrame.minY + 12))
                check(!MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen,
                      "a click on the popover around its menu closes just the menu")
            }
            await click(CGPoint(x: window.frame.minX + 60, y: window.frame.minY + 60))
            check(!MGFloating.shared.isPopoverOpen, "a click outside closes the popover")
        } else {
            check(false, "the test popover opened again")
        }
        MGFloating.shared.closeAll()

        check(nativeMenus == 0, "no system context or pop-up menu opened (\(nativeMenus))")
        say(failures.isEmpty ? "all chrome checks passed" : "\(failures.count) failed: \(failures.joined(separator: "; "))")
        return failures.isEmpty
    }
}
