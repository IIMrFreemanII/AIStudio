import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The Settings window's General tab, headless: what it shows from `SettingsModel`, what its controls write back to
/// it (what the app's bridge applies), and what its buttons ask the app to do.
@MainActor
final class SettingsPanelTests: XCTestCase {
    private func store() -> SettingsStore {
        let model = SettingsModel()
        model.libraryPath = "/Users/me/AIStudio"
        model.modelPath = "/models/qwen"
        model.outputDirectory = "/out"
        model.memoryTotalGB = 64
        model.enhanceDefault = "Rewrite the prompt."
        model.serverState = "running"
        model.serverStatus = "Running on port 8090"
        return SettingsStore(model: model)
    }

    private func texts(_ h: UIHarness) -> [String] { h.all(Text.self).filter(\.mounted).map(\.text) }
    /// The mounted button titled `title`: the button around its title's text.
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        h.all(Text.self).first { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
    }

    func testItShowsTheSettings() {
        let store = self.store()
        let h = UIHarness(size: float2(600, 2400)) { SettingsPanel(store: store) }
        let shown = self.texts(h)
        for text in ["Appearance", "Library", "Folders", "Graph Editor", "Memory", "Claude", "This Mac", "Prompt Styles",
                     "Prompt Assistant", "/Users/me/AIStudio", "/models/qwen", "/out", "51 GB", "Running on port 8090",
                     "Not installed", "Rewrite the prompt."] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertNotNil(self.button(h, "Stop Server"), "a running server can stop")
        XCTAssertNil(self.button(h, "Start Server"))
        XCTAssertNotNil(self.button(h, "Get Claude Code"), "Claude Code is not installed")
        XCTAssertNotNil(self.button(h, "Customize Enhance"))
    }

    func testItFollowsTheModel() {
        let store = self.store()
        let h = UIHarness(size: float2(600, 2400)) { SettingsPanel(store: store) }
        store.model.claudePath = "/usr/local/bin/claude"
        store.model.claudeVersion = "2.1.0"
        store.model.serverState = "stopped"
        store.model.libraryNext = "/Volumes/Work"
        store.model.memoryBudget = 0.5
        XCTAssertNotNil(h.settle())
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("2.1.0"))
        XCTAssertTrue(shown.contains("/Volumes/Work"), "the folder for the next launch")
        XCTAssertTrue(shown.contains("32 GB"))
        XCTAssertNil(self.button(h, "Get Claude Code"))
        XCTAssertNotNil(self.button(h, "Start Server"))
        XCTAssertNil(self.button(h, "Stop Server"))
    }

    func testTheControlsWriteTheModel() {
        let store = self.store()
        let h = UIHarness(size: float2(600, 2400)) { SettingsPanel(store: store) }
        let toggles = h.all(Toggle.self).filter(\.mounted)
        XCTAssertEqual(toggles.count, 4, "model wires, snap, minimap, the MetalGraphics chat")
        toggles[0].onIsOnChange?(true)
        toggles[1].onIsOnChange?(false)
        toggles[3].onIsOnChange?(true)
        XCTAssertTrue(store.model.showModelWires)
        XCTAssertFalse(store.model.snapToGrid)
        XCTAssertTrue(store.model.metalGraphicsChat)
        XCTAssertNotNil(h.settle())
        XCTAssertEqual(h.all(Toggle.self).filter(\.mounted).map(\.isOn), [true, false, true, true], "and show it")

        // The prompt assistant: Customize starts from the built-in prompt, in an editor; Use Default empties it.
        self.button(h, "Customize Enhance")?.action?()
        XCTAssertNotNil(h.settle())
        XCTAssertEqual(store.model.enhancePrompt, "Rewrite the prompt.")
        XCTAssertNotNil(self.button(h, "Use Default Enhance"))
        XCTAssertFalse(h.all(TextEditor.self).filter(\.mounted).isEmpty)
        self.button(h, "Use Default Enhance")?.action?()
        XCTAssertNotNil(h.settle())
        XCTAssertEqual(store.model.enhancePrompt, "")
    }

    func testButtonsAskTheApp() {
        let store = self.store()
        let asked = expectation(description: "actions")
        asked.expectedFulfillmentCount = 3
        var actions: [SettingsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            asked.fulfill()
        }, removeStyle: { _ in })
        let h = UIHarness(size: float2(600, 2400)) { SettingsPanel(store: store) }
        self.button(h, "Choose Output Folder…")?.action?()
        self.button(h, "Stop Server")?.action?()
        self.button(h, "Add Style")?.action?()
        wait(for: [asked], timeout: 2)
        XCTAssertEqual(actions, [.chooseOutputFolder, .stopServer, .addStyle])
    }

    func testTheStylesAreRowsBoundToTheirItems() {
        let store = self.store()
        let removed = expectation(description: "remove")
        var index: Int?
        store.setActions(perform: { _ in }, removeStyle: { i in
            index = i
            removed.fulfill()
        })
        store.setStyles([PromptStyleItem(name: "Cinematic", template: "{prompt}, film"),
                         PromptStyleItem(name: "Sketch", template: "pencil {prompt}")])
        let h = UIHarness(size: float2(600, 2400)) { SettingsPanel(store: store) }
        let fields = h.all(TextField.self).filter(\.mounted).map(\.text)
        XCTAssertTrue(fields.contains("Cinematic"))
        XCTAssertTrue(fields.contains("pencil {prompt}"))

        // A field's edit writes its item, which the bridge hears.
        let name = h.all(TextField.self).first { $0.mounted && $0.text == "Sketch" }
        name?.onTextChange?("Charcoal")
        XCTAssertEqual(store.styles[1].name, "Charcoal")

        // A new set of items (a restore) makes new rows.
        store.setStyles([PromptStyleItem(name: "Photo", template: "{prompt}")])
        XCTAssertNotNil(h.settle())
        let after = h.all(TextField.self).filter(\.mounted).map(\.text)
        XCTAssertTrue(after.contains("Photo"))
        XCTAssertFalse(after.contains("Cinematic"))

        self.button(h, "Remove")?.action?()
        wait(for: [removed], timeout: 2)
        XCTAssertEqual(index, 0)
    }

    func testItLooksAsRecorded() {
        let store = self.store()
        store.setStyles([PromptStyleItem(name: "Cinematic", template: "{prompt}, film")])
        let h = UIHarness(size: float2(600, 720)) { SettingsPanel(store: store) }
        // The theme is the process's: start light, and leave it light for the tests after this one.
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        XCTAssertNotNil(h.settle())
        assertSnapshot(h.snapshot(), named: "settings-general-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "settings-general-dark", testCase: self)
        h.context.setTheme(.light)
    }
}
