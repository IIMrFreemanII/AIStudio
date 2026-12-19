import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MGDesign
import MGSurfaces

extension SmokeTest {
    /// `--smoke-metalgraphics` (no model needed): the MetalGraphics preview (docs/metalgraphics-migration-plan.md,
    /// phase 1). The rail shows its panel; `TabsStore` mirrors the open tabs; the panel's New Tab and row clicks (its
    /// store requests) reach the model; and the automation commands `aistudio.inspect`, `tabs.new`, `tabs.select`,
    /// `state.save` and `state.restore` work on the same model.
    static func runMetalGraphics(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-metalgraphics] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        func mirrored() -> Bool {
            TabsStore.shared.tabs.map(\.id) == model.tabs.map(\.id)
                && TabsStore.shared.tabs.map(\.name) == model.tabs.map(\.name)
                && TabsStore.shared.tabs.first(where: \.isActive)?.id == model.activeTabID
        }
        let commands = AIStudioAutomation.commands
        func run(_ name: String, _ arguments: AutomationValue = .object([:])) async -> AutomationValue? {
            do { return try await commands[name]!(arguments) } catch {
                check(false, "\(name) threw \(error)")
                return nil
            }
        }

        // The rail's panel: shown (and opened here) because the preview is on in this run.
        let defaults = AppDefaults.shared
        let savedPanel = defaults.object(forKey: "sidebarPanel"), savedOpen = defaults.object(forKey: "sidebarOpen")
        defer {
            defaults.set(savedPanel, forKey: "sidebarPanel")
            defaults.set(savedOpen, forKey: "sidebarOpen")
        }
        check(MetalGraphicsPreview.isEnabled, "the preview is on")
        check(SidebarPanel.visible.contains(.metalGraphics), "the rail lists the MetalGraphics Preview panel")
        defaults.set(SidebarPanel.metalGraphics.rawValue, forKey: "sidebarPanel")
        defaults.set(true, forKey: "sidebarOpen")
        await settle()
        check(MGTestAnchors.frame("sidebar-tab:metalgraphics") != nil, "its rail item is on screen")

        // The bridge: the store mirrors the tabs, and follows a rename.
        check(TabsBridge.current != nil, "the window's model has a tabs bridge")
        check(mirrored(), "the store mirrors the open tabs")
        let revision = TabsStore.shared.revision
        model.active.name = "Smoke Renamed"
        await settle()
        check(mirrored() && TabsStore.shared.revision > revision, "a renamed tab reaches the store")

        // The panel's requests, as its New Tab button and rows send them.
        let before = model.tabs.count
        TabsStore.shared.requestNewTab()
        await settle()
        check(model.tabs.count == before + 1, "New Tab from the panel opens a tab")
        check(mirrored(), "the store shows the new tab, in front")
        let first = model.tabs[0].id
        TabsStore.shared.requestSelect(first)
        await settle()
        check(model.activeTabID == first, "a row click brings its tab in front")
        TabsStore.shared.requestSelect(UUID())
        await settle()
        check(model.activeTabID == first, "a request for a closed tab changes nothing")

        // The automation commands, on the same model.
        if let inspect = await run("aistudio.inspect") {
            check(inspect["tabs"].array?.count == model.tabs.count, "aistudio.inspect lists the tabs")
            check(inspect["activeTab"].string == first.uuidString, "aistudio.inspect names the tab in front")
        }
        if let added = await run("tabs.new") {
            check(added["added"].string == model.activeTabID.uuidString, "tabs.new opens a tab and brings it in front")
        }
        if await run("tabs.select", ["id": .string(first.uuidString)]) != nil {
            check(model.activeTabID == first, "tabs.select brings a tab in front")
        }
        do {
            _ = try await commands["tabs.select"]!(["id": .string(UUID().uuidString)])
            check(false, "tabs.select refuses an unknown id")
        } catch let error as AutomationError {
            check(error.code == "not_found", "tabs.select refuses an unknown id (not_found)")
        } catch {
            check(false, "tabs.select refuses an unknown id: \(error)")
        }
        let names = model.tabs.map(\.name)
        if let saved = await run("state.save") {
            _ = await run("tabs.new")
            if await run("state.restore", saved) != nil {
                check(model.tabs.map(\.name) == names, "state.restore brings back the saved tabs, by name")
                check(model.activeTabID == model.tabs[0].id, "state.restore brings back the tab in front")
            }
        }
        await settle()
        check(mirrored(), "the store mirrors the restored tabs")
        say(ok ? "PASS" : "FAILED")
        return ok
    }
}
