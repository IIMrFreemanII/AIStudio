import Foundation
import MetalGraphicsAutomationProtocol
import MetalGraphicsSmoke

/// AIStudio's smoke suite as MetalGraphics' smoke runner and in-memory tests run it (docs/Smoke.md in the library):
/// `--smoke-metalgraphics`'s scenario through the automation an agent uses, by command and by label, on a fresh copy
/// of the app each check. `AIStudioAppTests.SmokeTests` runs it in memory (`InProcessSmoke`, a headless app in the
/// test process). The launch-argument runs (`--smoke-metalgraphics` and the rest) stay what they are: they check the
/// real windows, the bridges' every command and the studios' work, which need the app's own process.
public enum AIStudioSmoke {
    public static let suite = SmokeSuite("AIStudio", width: 1440, height: 900, stateCommands: ["aistudio.inspect"]) { _ in
        Check("the main window opens on one workflow") { s in
            let inspected = try await s.command("aistudio.inspect")
            let tabs = inspected["tabs"].array ?? []
            try expect(tabs.count == 1, "a fresh launch has \(tabs.count) tabs")
            try expect(tabs.first?["active"].bool == true, "its tab is in front")
            let windows = try await s.windows()
            try expect(windows.contains { $0["scene"].string == "main" }, "the main window is open (\(windows.map { $0["scene"] }))")
        }

        Check("the session is isolated: a throwaway library and output folder") { s in
            let settings = try await s.command("settings.inspect")
            let library = settings["libraryPath"].string ?? "", output = settings["outputDirectory"].string ?? ""
            try expect(library.contains("AIStudio-library-"), "the library is \(library)")
            try expect(!library.isEmpty && output.hasPrefix(library + "/"), "the output folder is \(output), in the library")
        }

        Check("tabs: a new one, then back to the first") { s in
            let first = try await s.command("aistudio.inspect")["activeTab"]
            let added = try await s.command("tabs.new")
            try expect(added["tabs"].array?.count == 2, "tabs.new left \(added["tabs"].array?.count ?? 0) tabs")
            try expect(added["activeTab"] == added["added"], "the new tab is in front")
            let back = try await s.command("tabs.select", ["id": first])
            try expect(back["activeTab"] == first, "tabs.select brought the first back")
        }

        Check("a click on the tab strip's + opens the preset gallery") { s in
            try await s(Click("New workflow from a preset (⌘N); ⌘T for a blank text-to-image workflow"))
            try await s.eventually("the gallery", equals: true) {
                try await s.command("presets.inspect")["gallery"]["shown"].bool ?? false
            }
            try await s.command("presets.dismiss")
        }

        Check("settings: the window opens on each tab") { s in
            let agent = try await s.command("settings.open", ["tab": "agent"])
            try expect(agent["tab"].string == "agent", "settings.open agent shows \(agent["tab"])")
            try await s.eventually("the Settings window", equals: true) {
                try await s.windows().contains { $0["scene"].string == "settings" }
            }
            let general = try await s.command("settings.open", ["tab": "general"])
            try expect(general["tab"].string == "general", "settings.open general shows \(general["tab"])")
        }

        Check("the preset gallery opens and closes") { s in
            try await s.command("presets.gallery")
            let shown = try await s.command("presets.inspect")["gallery"]["shown"]
            try expect(shown == true, "presets.gallery left the gallery \(shown)")
            try await s.command("presets.dismiss")
            let closed = try await s.command("presets.inspect")["gallery"]["shown"]
            try expect(closed == false, "presets.dismiss left the gallery \(closed)")
        }

        Check("the Models window opens") { s in
            let models = try await s.command("models.open")
            try expect(models["catalog"].array != nil, "models.open returns the catalog")
            try await s.eventually("the Models window", equals: true) {
                try await s.windows().contains { $0["scene"].string == "models" }
            }
        }

        Check("the app graph finds the workflow and its nodes") { s in
            let tab = try await s.command("aistudio.inspect")["tabs"].array?.first
            guard let id = tab?["id"].string, let name = tab?["name"].string else { throw SmokeFailure("no tab to look for") }
            let found = try await s.command("appgraph.query", ["query": .string(name), "kinds": ["workflow"]])
            try expect(found["text"].string?.contains("mg://workflow/\(id)") == true, "appgraph.query \(name) did not find the tab")
            let explained = try await s.command("appgraph.explain", ["id": .string("mg://workflow/\(id)")])
            try expect(explained["text"].string?.contains("/node/") == true, "appgraph.explain lists no node")
        }

        Check("the tabs survive state.save and state.restore") { s in
            let saved = try await s.command("state.save")
            try await s.command("tabs.new")
            try await s.command("state.restore", saved)
            let tabs = try await s.command("aistudio.inspect")["tabs"].array ?? []
            try expect(tabs.count == (saved["tabs"].array?.count ?? -1), "state.restore left \(tabs.count) tabs")
        }

        Check("the app goes idle") { s in
            try await s(Wait(.idle, timeout: 10))
        }
    }
}
