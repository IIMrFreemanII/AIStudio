import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import MGSurfaces
import XCTest

/// The Servers panel's Language Models tab and its two sheets, headless: rows and fields from `LanguageModelsModel`,
/// and what their clicks, buttons and menus ask the app to do.
@MainActor
final class LanguageModelsPanelTests: XCTestCase {
    private static let qwen = "model:gpu-1|qwen3-30b"
    private static let tiny = "model:gpu-1|tiny"
    private static let claude = "model:claude|claude-sonnet"

    private func store() -> LanguageModelsStore {
        let store = LanguageModelsStore(model: LanguageModelsModel())
        store.model.canAdd = true
        let error = LLMRowItem(id: "error:gpu-2")
        error.kind = "error"
        error.title = "Box: The server didn't answer."
        let install = LLMRowItem(id: "install:gpu-1|gemma")
        install.kind = "install"
        install.title = "Gemma 4 27B"
        install.detail = "12 of 54 GB"
        install.progress = 0.22
        let qwen = LLMRowItem(id: Self.qwen)
        qwen.title = "Qwen3-30B-A3B"
        qwen.detail = "Modal · H100 · 64k context · vision"
        qwen.chipState = "ready"
        qwen.chipLabel = "Ready · H100 · $0.42 so far"
        qwen.chipHelp = "Running: $3.95 an hour while warm."
        qwen.powerTitle = "Shut Down GPU"
        qwen.macCopyShown = true
        qwen.help = "Chat with Qwen3-30B-A3B"
        let tiny = LLMRowItem(id: Self.tiny)
        tiny.title = "Tiny"
        tiny.detail = "Modal · L4 · 32k context · GGUF"
        tiny.chipState = "cold"
        tiny.chipLabel = "Cold · L4"
        tiny.failure = "Couldn't start: no L4 free"
        tiny.help = "Chat with Tiny"
        let claude = LLMRowItem(id: Self.claude)
        claude.title = "Claude Sonnet"
        claude.detail = "Subscription · 200k context"
        claude.subscription = true
        claude.help = "Chat with Claude Sonnet"
        let copy = LLMRowItem(id: "macCopy:gpu-1|qwen3-30b")
        copy.kind = "macCopy"
        copy.title = "Qwen3-30B-A3B"
        copy.detail = "Downloading 4.1 of 18.6 GB"
        copy.progress = 0.22
        store.setRows([error, install, qwen, tiny, claude, copy])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func help(_ h: UIHarness, _ text: String) -> Bool { h.all(HelpElement.self).contains { $0.mounted && $0.text == text } }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }

    private func asked(_ store: LanguageModelsStore, _ count: Int) -> (XCTestExpectation, () -> [LanguageModelsAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [LanguageModelsAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    func testItShowsErrorsInstallsModelsAndCopies() {
        let h = UIHarness(size: float2(300, 520)) { LanguageModelsPanel(store: self.store()) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Language Models", "Box: The server didn't answer.", "Gemma 4 27B", "12 of 54 GB", "Qwen3-30B-A3B",
                     "Ready · H100 · $0.42 so far", "Cold · L4", "Couldn't start: no L4 free", "Claude Sonnet",
                     "Downloading 4.1 of 18.6 GB"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains { $0.hasPrefix("Add any model") }, "no hint while there are models")
        XCTAssertTrue(self.help(h, "Chat with Qwen3-30B-A3B"))
        XCTAssertTrue(self.help(h, "Running: $3.95 an hour while warm."), "the chip's tooltip")
        XCTAssertTrue(self.help(h, "Cancel the Mac copy"))
        XCTAssertEqual(h.all(LLMModelRow.self).filter(\.mounted).count, 3)
    }

    func testTheEmptyTabSaysHowToAddAModel() {
        let store = LanguageModelsStore(model: LanguageModelsModel())
        store.model.hint = true
        let h = UIHarness(size: float2(300, 300)) { LanguageModelsPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Add any model by its Hugging Face link") })
        XCTAssertTrue(self.help(h, "Add a model from a Hugging Face link"))
    }

    func testRowsButtonsAndMenusAskTheApp() {
        let store = self.store()
        let (done, actions) = self.asked(store, 8)
        let h = UIHarness(size: float2(300, 520)) { LanguageModelsPanel(store: store) }
        h.settle()
        let rows = h.all(LLMModelRow.self).filter(\.mounted)
        let qwen = rows.first { $0.item.id == Self.qwen }!
        let tiny = rows.first { $0.item.id == Self.tiny }!
        let claude = rows.first { $0.item.id == Self.claude }!
        qwen.tapped()
        tiny.dismissFailure()
        let menu = qwen.menuEntries().compactMap { $0 as? MenuItem }
        XCTAssertEqual(menu.count, 5, "New Chat, Shut Down GPU, GPUs and Context…, Make Mac Copy…, Remove…")
        for item in menu { item.action?() }
        XCTAssertEqual(claude.menuEntries().compactMap { $0 as? MenuItem }.count, 1, "Claude's: New Chat only")
        h.all(LLMMacCopyRow.self).first { $0.mounted }?.cancel()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [
            .chat(Self.qwen), .dismissFailure(Self.tiny), .newChat(Self.qwen), .power(Self.qwen), .settings(Self.qwen),
            .macCopy(Self.qwen), .remove(Self.qwen), .cancelCopy("macCopy:gpu-1|qwen3-30b"),
        ])
    }

    func testAnActionInFlightGreysTheMenu() {
        let store = self.store()
        let qwen = store.item(Self.qwen)!
        qwen.powerTitle = "Shutting Down…"
        qwen.powerEnabled = false
        qwen.idle = false
        let h = UIHarness(size: float2(300, 520)) { LanguageModelsPanel(store: store) }
        h.settle()
        let row = h.all(LLMModelRow.self).first { $0.mounted && $0.item.id == Self.qwen }!
        let menu = row.menuEntries().compactMap { $0 as? MenuItem }
        XCTAssertEqual(menu.map(\.isEnabled), [true, false, false, true, false], "power, settings and Remove wait")
    }

    func testTheTabsSwitchBetweenServersAndLanguageModels() {
        let servers = ServersStore(model: ServersModel())
        let store = self.store()
        let h = UIHarness(size: float2(300, 520)) { ServersTabsPanel(servers: servers, store: store) }
        h.settle()
        XCTAssertFalse(self.texts(h).contains("Language Models"), "no switch without a GPU server")
        servers.model.hasGPUServers = true
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Language Models"), "the switch's segment")
        XCTAssertFalse(self.texts(h).contains("Qwen3-30B-A3B"))
        servers.model.tab = "languageModels"
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Qwen3-30B-A3B"), "the tab shows the models")
        servers.model.hasGPUServers = false
        h.settle()
        XCTAssertFalse(self.texts(h).contains("Qwen3-30B-A3B"), "the servers again when the last GPU server goes")
    }

    private func found(_ model: LanguageModelsModel) {
        model.addServers = [LLMChoice(id: "gpu-1", title: "Modal", checked: true), LLMChoice(id: "local", title: "This Mac")]
        model.addServerTitle = "Modal"
        model.addLink = "Qwen/Qwen3-30B-A3B-FP8"
        model.addFound = true
        model.addRepo = "Qwen/Qwen3-30B-A3B-FP8"
        model.addFacts = "qwen3_moe · 31 GB · FP8 · 128k context · MoE"
        model.addParsers = "Tool calls: hermes · thinking: qwen3"
        model.addGPUs = [LLMChoice(id: "H100", title: "H100 · $3.95/h · up to 128k (cheapest)", checked: true),
                         LLMChoice(id: "H200", title: "H200 · $4.54/h · up to 256k")]
        model.addGPUTitle = "H100 · $3.95/h · up to 128k (cheapest)"
        model.addContexts = [LLMChoice(id: "65536", title: "64k tokens", checked: true), LLMChoice(id: "131072", title: "128k tokens")]
        model.addContextTitle = "64k tokens"
        model.addName = "Qwen3-30B-A3B"
        model.addID = "qwen3-30b"
        model.addCanInstall = true
    }

    func testTheAddSheetLooksUpThenInstalls() {
        let store = LanguageModelsStore(model: LanguageModelsModel())
        store.model.addServers = [LLMChoice(id: "gpu-1", title: "Modal", checked: true)]
        let h = UIHarness(size: float2(560, 640)) { LLMAddPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.button(h, "Look Up")?.isDisabled ?? false, "Look Up needs a link")
        XCTAssertTrue(self.button(h, "Install")?.isDisabled ?? false, "Install needs a Look Up")
        XCTAssertFalse(self.texts(h).contains("Server"), "one server: no menu")
        self.found(store.model)
        h.settle()
        for text in ["Server", "Qwen/Qwen3-30B-A3B-FP8", "Tool calls: hermes · thinking: qwen3", "GPUs", "Context"] {
            XCTAssertTrue(self.texts(h).contains(text), "shows \(text)")
        }
        let (done, actions) = self.asked(store, 4)
        self.button(h, "Look Up")?.action?()
        self.button(h, "Install")?.action?()
        let sheet = h.all(LLMAddPanel.self).first { $0.mounted }!
        sheet.gpuEntries().compactMap { $0 as? MenuItem }.last?.action?()
        self.button(h, "Cancel")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.lookUp, .install, .gpu(1), .close])
    }

    func testThisMacChoosesAFile() {
        let store = LanguageModelsStore(model: LanguageModelsModel())
        store.model.addLocal = true
        let h = UIHarness(size: float2(560, 400)) { LLMAddPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Choose GGUF File…"))
        XCTAssertFalse(self.texts(h).contains("Vision projector"))
        store.model.addFile = "tiny-q4.gguf"
        store.model.addProjector = "mmproj-tiny.gguf"
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Vision projector") && self.texts(h).contains("Choose Another…"))
        let (done, actions) = self.asked(store, 2)
        self.button(h, "Choose GGUF File…")?.action?()
        self.button(h, "Remove")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.chooseFile, .removeProjector])
    }

    private func settings(_ store: LanguageModelsStore) {
        let m = store.model
        m.setTitle = "Qwen3-30B-A3B: GPUs, Context and Start-up"
        m.setLoaded = true
        m.setContexts = [LLMChoice(id: "65536", title: "64k tokens", checked: true), LLMChoice(id: "131072", title: "128k tokens")]
        m.setContextTitle = "64k tokens"
        m.setGPUs = [LLMChoice(id: "H100", title: "H100 · $3.95/h", checked: true), LLMChoice(id: "H200", title: "H200 · $4.54/h")]
        m.setGPUTitle = "H100 · $3.95/h"
        m.setFallbacks = true
        m.setFallbackTitle = "If the GPU doesn't come within 2 min"
        m.setFallbackChoices = [LLMChoice(id: "2× L40S", title: "2× L40S · $3.90/h")]
        m.setAgents = "≈ 2 agents at once at this context"
        m.setLoadFormats = [LLMChoice(id: "auto", title: "Standard"), LLMChoice(id: "processed", title: "Fast start", checked: true),
                            LLMChoice(id: "runai", title: "Run:ai streamer")]
        m.setLoadFormatTitle = "Fast start"
        m.setHasMTP = true
        m.setColdStart = "Starts take about 1 min 44 s (typical of the last 4)."
        m.setLastStart = "Last start: 1 min 39 s. Waiting for a GPU 11 s · Loading weights 39 s"
        let fallback = LLMFallbackItem(id: "fallback:H200")
        fallback.title = "1. Try H200"
        fallback.price = "$4.54/h"
        store.setFallbacks([fallback])
    }

    func testTheSettingsSheetSavesAndOrdersItsFallbacks() {
        let store = LanguageModelsStore(model: LanguageModelsModel())
        store.model.setTitle = "Qwen3-30B-A3B: GPUs, Context and Start-up"
        let h = UIHarness(size: float2(520, 760)) { LLMSettingsPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.button(h, "Save")?.isDisabled ?? false, "Save waits for the plan")
        self.settings(store)
        h.settle()
        for text in ["Context", "GPUs", "If the GPU doesn't come within 2 min", "1. Try H200", "Start-up", "Weight loading",
                     "Fast start", "Replies", "Starts take about 1 min 44 s (typical of the last 4)."] {
            XCTAssertTrue(self.texts(h).contains(text), "shows \(text)")
        }
        XCTAssertNil(self.button(h, "Save and Restart"), "a model that doesn't run has no restart")
        store.model.setRunning = true
        h.settle()
        let (done, actions) = self.asked(store, 6)
        let sheet = h.all(LLMSettingsPanel.self).first { $0.mounted }!
        sheet.contextEntries().compactMap { $0 as? MenuItem }.last?.action?()
        sheet.fallbackEntries().compactMap { $0 as? MenuItem }.first?.action?()
        h.all(LLMFallbackRow.self).first { $0.mounted }?.remove()
        sheet.loadFormatEntries().compactMap { $0 as? MenuItem }.first?.action?()
        self.button(h, "Save and Restart")?.action?()
        self.button(h, "Save")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.setContext(131072), .addFallback(0), .removeFallback(0), .loadFormat("auto"),
                                   .save(restart: true), .save(restart: false)])
    }

    func testItLooksAsRecorded() {
        let panel = UIHarness(size: float2(300, 520)) { LanguageModelsPanel(store: self.store()) }
        let addStore = LanguageModelsStore(model: LanguageModelsModel())
        self.found(addStore.model)
        let add = UIHarness(size: float2(560, 600)) { LLMAddPanel(store: addStore) }
        let setStore = LanguageModelsStore(model: LanguageModelsModel())
        self.settings(setStore)
        let settings = UIHarness(size: float2(520, 720)) { LLMSettingsPanel(store: setStore) }
        for (h, name) in [(panel, "language-models"), (add, "llm-add"), (settings, "llm-settings")] {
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
