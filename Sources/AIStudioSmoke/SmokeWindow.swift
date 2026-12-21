import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MGSurfaces

extension SmokeTest {
    /// The main window as one MetalGraphics tree: the rail switches the sidebar's panel (MetalGraphics or SwiftUI) and
    /// closes it, the columns toggle and resize (saved in the settings), Home puts the welcome page in front.
    @MainActor
    static func checkWindow(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard MainWindowBridge.current != nil else { return check(false, "the window has a main window bridge") }
        let d = AppDefaults.shared
        let keys = ["sidebarOpen", "sidebarPanel", "showInspector", "inspectorWidth"]
        let saved = keys.map { d.object(forKey: $0) }
        let tab = model.activeTabID
        defer {
            for (key, value) in zip(keys, saved) { d.set(value, forKey: key) }
            model.activate(tab)
        }
        // View ▸ Show Next Open Item and Switch to Last Used, between two workflows.
        let second = model.newTab()
        model.activate(tab)
        if let r = await run("window.showOpenItem", ["by": .number(1)]) {
            check(model.activeTabID != tab && r["item"].string == second.name, "window.showOpenItem goes to the next open item")
        }
        if await run("window.showOpenItem", ["last": true]) != nil {
            check(model.activeTabID == tab, "and with last, back to the last used")
        }
        // Window ▸ <an open item> (⌘1–⌘9): by its place in the menu's list, and by its title.
        second.name = "Smoke Second"
        if let place = model.windowMenuItems.firstIndex(of: .workflow(second.id)),
           let r = await run("window.showOpenItem", ["index": .number(Double(place + 1))]) {
            check(model.activeTabID == second.id && r["item"].string == "Smoke Second", "window.showOpenItem with index shows the menu's item \(place + 1)")
        } else {
            check(false, "the Window menu lists the second workflow")
        }
        if let first = model.tabs.first(where: { $0.id == tab }).map(\.name),
           await run("window.showOpenItem", ["title": .string(first)]) != nil {
            check(model.activeTabID == tab, "window.showOpenItem with title shows the item of that title (\(first))")
        }
        for (arguments, code) in [(["index": 0] as AutomationValue, "invalid_argument"), (["index": 10], "invalid_argument"),
                                  (["title": "No Such Item"], "not_found")] {
            do {
                _ = try await commands["window.showOpenItem"]!(arguments)
                check(false, "window.showOpenItem refuses \(arguments)")
            } catch let error as AutomationError {
                check(error.code == code, "window.showOpenItem refuses \(arguments) (\(error.code))")
            } catch {
                check(false, "window.showOpenItem: \(error)")
            }
        }
        check(model.activeTabID == tab, "and a refusal shows nothing else")
        model.closeTab(second.id)
        model.activate(tab)
        if let r = await run("window.inspect", .object([:])) {
            check(r["front"].string == "workflow", "the workflow is in front")
            let rail = r["rail"].array ?? []
            check(rail.first?["id"].string == "home" && rail.contains { $0["id"].string == "queue" },
                  "the rail lists Home and the panels")
        }
        if let r = await run("window.panel", ["panel": "assets"]) {
            check(r["sidebar"]["open"].bool == true && r["sidebar"]["panel"].string == "assets",
                  "window.panel opens a MetalGraphics panel in the tree")
            check(r["rail"].array?.first { $0["id"].string == "assets" }?["selected"].bool == true, "its rail icon is selected")
        }
        if let r = await run("window.panel", ["panel": "movies"]) {
            check(r["sidebar"]["panel"].string == "movies",
                  "the Movies panel is in the tree (MGStudios)")
        }
        if let r = await run("window.panel", ["panel": "objects"]) {
            check(r["sidebar"]["panel"].string == "objects", "window.panel shows the 3D Objects panel (the tree's)")
        }
        if let r = await run("window.sidebar", ["open": false]) {
            check(r["sidebar"]["open"].bool == false, "window.sidebar closes the sidebar")
        }
        if let r = await run("window.toggle", ["what": "inspector", "on": false]) {
            check(r["inspector"]["shown"].bool == false, "window.toggle hides the inspector")
        }
        _ = await run("window.toggle", ["what": "inspector", "on": true])
        if let r = await run("window.resize", ["column": "inspector", "to": 400]) {
            check(r["inspector"]["width"].number == 400, "window.resize widens the inspector")
        }
        try? await Task.sleep(for: .milliseconds(200))
        check((d.object(forKey: "inspectorWidth") as? Double) == 400, "a column's width is saved in the settings")
        do {
            _ = try await commands["window.resize"]!(["column": "nowhere", "to": 10])
            check(false, "window.resize refuses an unknown column")
        } catch let error as AutomationError {
            check(true, "window.resize refuses an unknown column (\(error.code))")
        } catch {
            check(false, "window.resize: \(error)")
        }
        // Window ▸ AIStudio (`window.show`): the main window, put away, comes forward again.
        if let w = AIStudioAutomation.mainNSWindow() {
            w.orderOut(nil)
            if let r = await run("window.show", .object([:])) {
                check(r["window"]["visible"].bool == true && w.isVisible, "window.show brings the main window forward (\(r["window"]))")
            }
            if !w.isVisible { w.makeKeyAndOrderFront(nil) }
        } else {
            check(false, "the main window has its AppKit window")
        }
        if let r = await run("window.home", .object([:])) {
            check(r["front"].string == "welcome" && r["inspector"]["shown"].bool == false,
                  "window.home puts the welcome page in front, the inspector away")
        }
        model.activate(tab)
        try? await Task.sleep(for: .milliseconds(200))
        if let r = await run("window.inspect", .object([:])) {
            check(r["front"].string == "workflow" && r["inspector"]["shown"].bool == true, "the workflow comes back")
        }
    }
}
