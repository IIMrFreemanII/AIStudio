import AppKit
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGSurfaces
import XCTest

/// The main window's alert (model code's `AlertPresenting`, phase 5.11) and the in-app file picker, headless: what
/// they show and what their buttons ask main to do, and how they look.
@MainActor
final class WindowAlertsTests: XCTestCase {
    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

    private func button(_ h: UIHarness, _ title: String) -> Button? {
        (h.all(Text.self) + h.overlayAll(Text.self)).last { $0.mounted && $0.text == title }?.nearestAncestor(Button.self)
    }

    // MARK: The alert

    private func alertStore() -> MainWindowStore {
        let store = MainWindowStore()
        store.model.panel = "workflows"
        store.model.title = "Untitled"
        store.model.alertID = 7
        store.model.alertTitle = "Save changes to “Fox at Sunrise”?"
        store.model.alertMessage = "Your changes are lost if you don't save them."
        store.model.alertButtons = [WindowAlertButton(id: 0, label: "Save"), WindowAlertButton(id: 1, label: "Don't Save", role: .destructive),
                                    WindowAlertButton(id: 2, label: "Cancel", role: .cancel)]
        store.model.alertShown = true
        return store
    }

    func testTheAlertShowsItsButtonsAndAnswersByPlace() {
        let store = self.alertStore()
        var asked: [MainWindowAction] = []
        let done = expectation(description: "answer")
        done.expectedFulfillmentCount = 1
        store.setActions(perform: { action in
            if case .answerAlert = action {
                asked.append(action)
                done.fulfill()
            }
        })
        let h = UIHarness(size: float2(1200, 760)) { MainWindow(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Save changes to “Fox at Sunrise”?", "Your changes are lost if you don't save them.", "Save", "Don't Save", "Cancel"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        self.button(h, "Don't Save")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.answerAlert(id: 7, button: 1)])
    }

    // MARK: The file picker

    private func pickerStore(save: Bool) -> FilePickerStore {
        let store = FilePickerStore(model: FilePickerModel())
        let m = store.model
        m.shown = true
        m.title = save ? "Save Workflow" : "Open"
        m.message = save ? "Workflows are kept in the library; subfolders are fine." : "Open a workflow, or a PNG, video or sound made by AIStudio to restore its graph."
        m.save = save
        m.rootTitles = save ? ["Workflows"] : ["Workflows", "Output"]
        m.name = save ? "Fox at Sunrise" : ""
        m.canCommit = save
        m.empty = false
        func entry(_ name: String, folder: Bool, detail: String = "", selected: Bool = false) -> FilePickerEntry {
            let e = FilePickerEntry(id: "/library/workflows/" + name)
            e.name = name
            e.isFolder = folder
            e.symbol = folder ? "folder" : "doc"
            e.detail = detail
            e.selected = selected
            return e
        }
        store.setEntries([entry("Portraits", folder: true), entry("Video", folder: true),
                          entry("Fox at Sunrise", folder: false, detail: "21 Dec 09:12", selected: !save),
                          entry("Lighthouse", folder: false, detail: "20 Dec 18:40")])
        store.setCrumbs([FilePickerCrumb(depth: 0, title: "Workflows")])
        return store
    }

    func testThePickerListsAndAsksTheApp() {
        let store = self.pickerStore(save: false)
        var asked: [FilePickerAction] = []
        let done = expectation(description: "picker")
        done.expectedFulfillmentCount = 3
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(FilePickerPanel.width, FilePickerPanel.height)) { FilePickerPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Open", "Workflows", "Output", "Portraits", "Video", "Fox at Sunrise", "21 Dec 09:12", "Lighthouse", "Browse in Finder…", "Cancel"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        self.button(h, "Browse in Finder…")?.action?()
        self.button(h, "Cancel")?.action?()
        store.model.canCommit = true  // a file chosen
        h.settle()
        self.button(h, "Open")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.browse, .cancel, .commit])
    }

    func testSaveHasANameFieldAndNewFolder() {
        let store = self.pickerStore(save: true)
        let h = UIHarness(size: float2(FilePickerPanel.width, FilePickerPanel.height)) { FilePickerPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Save Workflow", "Save As", "New Folder", "Save"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "Fox at Sunrise" }, "named after the workflow")
        XCTAssertFalse(shown.contains("Output"), "one location: no picker")
    }

    func testTheyLookAsRecorded() {
        let alert = UIHarness(size: float2(1200, 760)) { MainWindow(store: self.alertStore()) }
        let open = UIHarness(size: float2(FilePickerPanel.width, FilePickerPanel.height)) { FilePickerPanel(store: self.pickerStore(save: false)) }
        let save = UIHarness(size: float2(FilePickerPanel.width, FilePickerPanel.height)) { FilePickerPanel(store: self.pickerStore(save: true)) }
        ResultsStore.shared.model.collapsed = true
        defer { ResultsStore.shared.model.collapsed = false }
        for (h, name) in [(alert, "window-alert"), (open, "file-picker-open"), (save, "file-picker-save")] {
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
