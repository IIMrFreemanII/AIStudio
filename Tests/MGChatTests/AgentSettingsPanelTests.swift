import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import XCTest

/// Settings ▸ Coding Agent and its Tool Use sheet, headless: the settings and lists from `AgentSettingsModel`, and
/// what their buttons and switches ask the app to do.
@MainActor
final class AgentSettingsPanelTests: XCTestCase {
    private func store() -> AgentSettingsStore {
        let store = AgentSettingsStore(model: AgentSettingsModel())
        let m = store.model
        m.searchKeySaved = true
        m.graphifyPath = "/Users/me/.local/bin/graphify"
        m.toolCallCount = 42
        m.mcpServers = [AgentSettingsRow(id: "files|app", title: "files", detail: "App · Connected · 3 tools", tone: "success"),
                        AgentSettingsRow(id: "web|app", title: "web", detail: "App · Not started", on: false)]
        m.mcpProject = "Shop"
        m.mcpProjectServers = [AgentSettingsRow(id: "db|project", title: "db", detail: "Project · Not trusted", tone: "warning", disabled: true)]
        m.mcpProjectTrusted = false
        m.schedules = [AgentSettingsRow(id: "s1", title: "Check the build", detail: "Shop · Every 30 min · next 09:30")]
        m.hooks = [AgentSettingsRow(id: "h1", title: "PreToolUse · Bash → ./lint.sh", detail: "settings.json")]
        m.hookRuns = [AgentSettingsRow(id: "r1", title: "09:12 PreToolUse ./lint.sh", detail: "exit 0 · 0.2 s", tone: "success")]
        m.skills = [AgentSettingsRow(id: "release", title: "release (Studio)", detail: "Cut a release and write its notes."),
                    AgentSettingsRow(id: "draft", title: "draft", detail: "Draft a design doc.", on: false)]
        return store
    }

    private func texts(_ h: UIHarness) -> [String] {
        (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text)
    }

    private func button(_ h: UIHarness, _ title: String) -> Button? {
        (h.all(Text.self) + h.overlayAll(Text.self)).last { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
    }

    private func labelled(_ h: UIHarness, _ label: String) -> Button? {
        (h.all(Button.self) + h.overlayAll(Button.self)).first { $0.mounted && $0.accessibilityLabel == label }
    }

    private func toggle(_ h: UIHarness, _ label: String) -> Toggle? {
        h.all(Toggle.self).first { $0.mounted && $0.accessibilityLabel == label }
    }

    private func asked(_ store: AgentSettingsStore, _ count: Int) -> (XCTestExpectation, () -> [AgentSettingsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [AgentSettingsAction] = []
        store.setActions { action in
            actions.append(action)
            done.fulfill()
        }
        return (done, { actions })
    }

    func testItShowsTheSettingsAndTheLists() {
        let h = UIHarness(size: float2(600, 3000)) { AgentSettingsPanel(store: self.store()) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Web Search", "Saved", "Coding Agent", "Project Map", "/Users/me/.local/bin/graphify", "Flows", "30",
                     "42 tool calls logged on this Mac", "files", "App · Connected · 3 tools", "Project: Shop",
                     "Project · Not trusted", "Check the build", "Shop · Every 30 min · next 09:30",
                     "PreToolUse · Bash → ./lint.sh", "Recent runs", "09:12 PreToolUse ./lint.sh", "release (Studio)",
                     "Cut a release and write its notes."] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(self.toggle(h, "Use web")?.isOn, false, "a server turned off")
        XCTAssertEqual(self.toggle(h, "Use the draft skill")?.isOn, false, "a skill turned off")
        XCTAssertEqual(self.labelled(h, "Reconnect db")?.isDisabled, true, "an untrusted project's server can't reconnect")
    }

    func testListsFollowTheModel() {
        let store = self.store()
        let h = UIHarness(size: float2(600, 3000)) { AgentSettingsPanel(store: store) }
        h.settle()
        store.model.schedules = []
        store.model.mcpEnabled = false
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("None yet. Type /schedule in a coding chat or the Studio agent."))
        XCTAssertFalse(shown.contains("App · Connected · 3 tools"), "MCP off hides the servers")
    }

    func testButtonsAndSwitchesAskTheApp() {
        let store = self.store()
        store.model.searchKeyDraft = "key"
        let (done, actions) = self.asked(store, 10)
        let h = UIHarness(size: float2(600, 3000)) { AgentSettingsPanel(store: store) }
        h.settle()
        self.button(h, "Save Key")?.action?()
        self.button(h, "Studio Memory…")?.action?()
        self.button(h, "Show Tool Use…")?.action?()
        self.button(h, "Open mcp.json")?.action?()
        self.button(h, "Trust Project's MCP Servers")?.action?()
        self.labelled(h, "Reconnect files")?.action?()
        self.toggle(h, "Use web")?.onIsOnChange?(true)
        self.toggle(h, "Use the draft skill")?.onIsOnChange?(true)
        self.labelled(h, "Delete Schedule")?.action?()
        self.button(h, "New Skill…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [
            .saveSearchKey, .studioMemory, .toolUse, .openMCPFile, .trustMCPProject, .reconnectMCP("files|app"),
            .setMCPServer("web|app", true), .setSkill("draft", true), .deleteSchedule("s1"), .newSkill,
        ])
    }

    private func toolUse(_ m: AgentSettingsModel) {
        m.toolUseShown = true
        m.toolUseAgents = ["coding", "studio"]
        m.toolUseModels = ["qwen3-30b"]
        var bash = ToolUseRow()
        bash.tool = "bash"
        bash.calls = 120
        bash.failed = 9
        bash.percent = "8%"
        bash.denied = 2
        bash.topError = "exit 1 ×6"
        bash.errors = ["exit 1 ×6", "timed out ×3"]
        var read = ToolUseRow()
        read.tool = "read_file"
        read.calls = 300
        read.percent = "0%"
        m.toolUseRows = [bash, read]
        m.toolUseSelected = "bash"
    }

    func testToolUseListsToolsAndAsksBeforeClearing() {
        let store = self.store()
        self.toolUse(store.model)
        let (done, actions) = self.asked(store, 4)
        let h = UIHarness(size: float2(760, 480)) { ToolUseSheet(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Tool Use", "bash", "120", "8%", "exit 1 ×6", "timed out ×3", "read_file"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        (h.all(Text.self).last { $0.mounted && $0.text == "read_file" })?.nearestAncestor(ListRow.self)?.action?()
        self.labelled(h, "Clear Log")?.action?()
        store.model.toolUseConfirmClear = true
        h.settle()
        self.labelled(h, "Clear the Log Now")?.action?()
        self.button(h, "Done")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.toolUseSelect("read_file"), .toolUseClear, .toolUseClearConfirm, .toolUseClose])
    }

    func testItLooksAsRecorded() {
        let tab = UIHarness(size: float2(600, 720)) { AgentSettingsPanel(store: self.store()) }
        let sheetStore = self.store()
        self.toolUse(sheetStore.model)
        let sheet = UIHarness(size: float2(760, 480)) { ToolUseSheet(store: sheetStore) }
        for (h, name) in [(tab, "settings-agent"), (sheet, "settings-tool-use")] {
            h.context.setTheme(.light)
            h.settle()
            assertSnapshot(h.snapshot(), named: "\(name)-light", testCase: self)
            h.context.setTheme(.dark)
            h.settle()
            assertSnapshot(h.snapshot(), named: "\(name)-dark", testCase: self)
            h.context.setTheme(.light)
        }
    }
}
