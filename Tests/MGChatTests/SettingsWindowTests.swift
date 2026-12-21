import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import MGSurfaces
import XCTest

/// The Settings window as one tree, headless: its tab bar over General and Coding Agent, the tab kept in the window's
/// scene storage, a tab chosen from main (`settings.open {tab}`), and what it tells main when it opens.
@MainActor
final class SettingsWindowTests: XCTestCase {
    private func store() -> SettingsWindowStore {
        let general = SettingsModel()
        general.libraryPath = "/Users/me/AIStudio"
        general.modelPath = "/models/qwen"
        general.outputDirectory = "/out"
        general.memoryTotalGB = 64
        general.serverState = "running"
        general.serverStatus = "Running on port 8090"
        let agent = AgentSettingsModel()
        agent.searchKeySaved = true
        agent.toolCallCount = 42
        agent.mcpServers = [AgentSettingsRow(id: "files|app", title: "files", detail: "App · Connected · 3 tools", tone: "success")]
        agent.skills = [AgentSettingsRow(id: "release", title: "release (Studio)", detail: "Cut a release and write its notes.")]
        return SettingsWindowStore(model: SettingsWindowModel(), general: SettingsStore(model: general),
                                   agent: AgentSettingsStore(model: agent))
    }

    private func scene(_ storage: UISceneStorage = UISceneStorage(sharesLastUsed: false)) -> WindowScene {
        WindowScene(sceneID: "settings", storage: storage)
    }

    private func texts(_ h: UIHarness) -> [String] { h.all(Text.self).filter(\.mounted).map(\.text) }

    private func tab(_ h: UIHarness, _ title: String) -> Text? {
        h.all(Text.self).first { $0.mounted && $0.text == title && $0.nearestAncestor(Picker.self) != nil }
    }

    func testItOpensOnGeneralAndSwitchesTabsFromItsTabBar() throws {
        let store = self.store()
        let scene = self.scene()
        let h = UIHarness(size: float2(600, 720)) { SettingsWindow(scene: scene, store: store) }
        h.settle()
        XCTAssertEqual(store.model.tab, "general")
        XCTAssertTrue(self.texts(h).contains("Graph Editor"), "General's settings")
        XCTAssertFalse(self.texts(h).contains("Web Search"))

        let agent = try XCTUnwrap(self.tab(h, "Coding Agent"), "the tab bar has Coding Agent")
        h.click(at: agent.position + agent.getSize() / 2)
        h.settle()
        XCTAssertEqual(store.model.tab, "agent", "a click on its tab chooses it")
        XCTAssertTrue(self.texts(h).contains("Web Search"), "Coding Agent's settings")
        XCTAssertFalse(self.texts(h).contains("Graph Editor"))
        XCTAssertEqual(scene.storage.value(SettingsWindow.tabKey, default: SettingsTab.general), .agent,
                       "the window's storage keeps it")

        let general = try XCTUnwrap(self.tab(h, "General"))
        h.click(at: general.position + general.getSize() / 2)
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Graph Editor"))
        XCTAssertEqual(scene.storage.value(SettingsWindow.tabKey, default: SettingsTab.agent), .general)
    }

    func testItReopensOnTheTabItsStorageKeeps() {
        let store = self.store()
        let storage = UISceneStorage(sharesLastUsed: false)
        storage.set(SettingsTab.agent, for: SettingsWindow.tabKey)
        let h = UIHarness(size: float2(600, 720)) { SettingsWindow(scene: self.scene(storage), store: store) }
        h.settle()
        XCTAssertEqual(store.model.tab, "agent")
        XCTAssertTrue(self.texts(h).contains("Web Search"))
    }

    func testATabChosenFromMainWins() {
        let store = self.store()
        let storage = UISceneStorage(sharesLastUsed: false)
        storage.set(SettingsTab.general, for: SettingsWindow.tabKey)
        // `settings.open {tab: agent}` before the window opens: it opens on that tab, not the stored one.
        store.select(.agent)
        let h = UIHarness(size: float2(600, 720)) { SettingsWindow(scene: self.scene(storage), store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Web Search"))
        XCTAssertEqual(storage.value(SettingsWindow.tabKey, default: SettingsTab.general), .agent)
        // And in the open window.
        store.select(.general)
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Graph Editor"))
        XCTAssertEqual(storage.value(SettingsWindow.tabKey, default: SettingsTab.agent), .general)
    }

    func testItTellsMainItOpened() {
        let store = self.store()
        let opened = expectation(description: "opened")
        store.setActions { action in if action == .opened { opened.fulfill() } }
        let h = UIHarness(size: float2(600, 720)) { SettingsWindow(scene: self.scene(), store: store) }
        h.settle()
        wait(for: [opened], timeout: 2)
    }

    func testItLooksAsRecorded() {
        for tab in SettingsTab.allCases {
            let store = self.store()
            let storage = UISceneStorage(sharesLastUsed: false)
            storage.set(tab, for: SettingsWindow.tabKey)
            let h = UIHarness(size: float2(600, 720)) { SettingsWindow(scene: self.scene(storage), store: store) }
            let name = "settings-window-\(tab.rawValue)"
            h.context.setTheme(.light)
            h.settle()
            assertSnapshot(h.snapshot(), named: "\(name)-light", testCase: self)
            h.context.setTheme(.dark)
            h.settle()
            assertSnapshot(h.snapshot(), named: "\(name)-dark", testCase: self)
        }
    }
}
