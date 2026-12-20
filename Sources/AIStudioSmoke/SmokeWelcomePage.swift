import AIStudioAppCore
import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MGDesign
import MGSurfaces

extension SmokeTest {
    /// The welcome page in the window's tree: Home shows it with its idea box and start cards, its recents are read,
    /// Show All opens a sidebar panel, Workflow › Blank brings the workflow back, and the commands refuse what they
    /// can't do.
    @MainActor
    static func checkWelcomePage(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard WelcomeBridge.current != nil else { return check(false, "the window has a welcome page bridge") }
        let d = AppDefaults.shared
        let keys = ["sidebarOpen", "sidebarPanel"]
        let saved = keys.map { d.object(forKey: $0) }
        let tab = model.activeTabID
        defer {
            for (key, value) in zip(keys, saved) { d.set(value, forKey: key) }
            model.activate(tab)
        }
        _ = await run("window.home", .object([:]))
        var page = await run("welcome.inspect", .object([:]))
        for _ in 0..<40 where page?["loaded"].bool != true {
            try? await Task.sleep(for: .milliseconds(100))
            page = await run("welcome.inspect", .object([:]))
        }
        check(page?["shown"].bool == true && page?["loaded"].bool == true, "Home shows the welcome page, its recents read")
        check(page?["note"].string?.isEmpty == false, "the idea box says what happens next: \(page?["note"].string ?? "")")
        try? await Task.sleep(for: .milliseconds(200))
        check(MGTestAnchors.frame("welcome-page") != nil && MGTestAnchors.frame("welcome-ask") != nil
              && MGTestAnchors.frame("welcome-start:workflow") != nil,
              "the page, its idea box and its start cards are on screen (the Studio agent's anchors)")
        if let r = await run("welcome.showAll", ["panel": "workflows"]) {
            check(r["shown"].bool == true && d.string(forKey: "sidebarPanel") == "workflows" && d.object(forKey: "sidebarOpen") as? Bool == true,
                  "Show All opens the sidebar on its panel, the page staying in front")
        }
        do {
            _ = try await commands["welcome.made"]!(["index": 100_000])
            check(false, "welcome.made refuses a tile that isn't there")
        } catch let error as AutomationError {
            check(true, "welcome.made refuses a tile that isn't there (\(error.code))")
        } catch {
            check(false, "welcome.made: \(error)")
        }
        do {
            _ = try await commands["welcome.open"]!(["id": "chat:nothing"])
            check(false, "welcome.open refuses a recent that isn't there")
        } catch let error as AutomationError {
            check(error.code == "not_found", "welcome.open refuses a recent that isn't there (\(error.code))")
        } catch {
            check(false, "welcome.open: \(error)")
        }
        do {
            _ = try await commands["welcome.start"]!(["kind": "nothing"])
            check(false, "welcome.start refuses an unknown kind")
        } catch let error as AutomationError {
            check(true, "welcome.start refuses an unknown kind (\(error.code))")
        } catch {
            check(false, "welcome.start: \(error)")
        }
        if page?["agentReady"].bool == false {
            do {
                _ = try await commands["welcome.ask"]!(["text": "a red fox"])
                check(false, "welcome.ask refuses without a language model")
            } catch let error as AutomationError {
                check(error.code == "not_ready", "welcome.ask refuses without a language model (\(error.code))")
            } catch {
                check(false, "welcome.ask: \(error)")
            }
        }
        if model.isSessionEmpty(), let r = await run("welcome.start", ["kind": "blank"]) {
            check(r["shown"].bool == false && model.workflowInFront, "Workflow › Blank brings the blank workflow forward")
        }
        _ = await run("welcome.reload", .object([:]))
    }
}
