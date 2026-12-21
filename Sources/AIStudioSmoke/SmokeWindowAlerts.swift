import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsAutomation
import MGSurfaces

extension SmokeTest {
    /// The main window's alerts and in-app file picker, in its tree (phase 5.11): closing a workflow with changes asks
    /// Save / Don't Save / Cancel, a second alert waits for the first, Save As saves into a new folder of the
    /// session's temporary library (and asks before replacing), File ▸ Open lists both roots and opens what it saved.
    /// Nothing outside the session's library is touched.
    @MainActor
    static func checkWindowAlerts(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        func settle(_ s: Double = 0.3) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }
        func refuses(_ name: String, _ arguments: AutomationValue, _ code: String, _ what: String) async {
            do {
                _ = try await commands[name]!(arguments)
                check(false, "\(name) refuses \(what)")
            } catch let error as AutomationError {
                check(error.code == code, "\(name) refuses \(what) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        func until(_ name: String, _ done: (AutomationValue) -> Bool) async -> AutomationValue? {
            var r = await run(name, .object([:]))
            for _ in 0..<40 where !(r.map(done) ?? false) {
                await settle(0.1)
                r = await run(name, .object([:]))
            }
            return r
        }
        func titles(_ r: AutomationValue?) -> [String] { r?["alert"]["buttons"].array?.compactMap { $0["label"].string } ?? [] }
        func names(_ r: AutomationValue?) -> [String] { r?["entries"].array?.compactMap { $0["name"].string } ?? [] }

        let library = model.library.workflows
        check(!library.path.hasPrefix(NSHomeDirectory() + "/Documents"), "the check runs in the session's own library")
        await refuses("alert.choose", ["button": "OK"], "invalid_state", "with no alert up")
        await refuses("filePicker.cancel", .object([:]), "invalid_state", "with no picker up")

        // MARK: the alert, and the queue behind it

        let tab = model.newTab()
        tab.name = "Smoke Alert"
        if let te = model.firstNode(ofType: "TextEncode") {
            model.setLiteral(.string("dirty"), node: te.id, input: "prompt", undoManager: model.activeUndoManager)
        }
        await settle()
        _ = await run("workflows.close", ["id": .string(tab.id.uuidString)])
        var r = await until("alert.inspect") { $0["alert"]["shown"].bool == true }
        check(r?["alert"]["title"].string == "Save changes to “Smoke Alert”?" && titles(r) == ["Save", "Don't Save", "Cancel"],
              "closing a workflow with changes asks Save / Don't Save / Cancel, in the window's alert")
        let window = MainWindowStore.shared.model
        check(window.alertShown && window.alertButtons.map(\.label) == ["Save", "Don't Save", "Cancel"]
              && window.alertButtons.last?.role == .cancel && window.alertButtons[1].role == .destructive,
              "the window's tree has it up, its buttons by place and role")
        model.alerts.alert("Smoke second", message: "Asked while the first is up.", actions: [.cancel("OK")])
        r = await run("alert.inspect", .object([:]))
        check(r?["queued"].number == 1 && r?["alert"]["title"].string?.hasPrefix("Save changes") == true,
              "a second alert waits while the first is up")
        await refuses("alert.choose", ["button": "Nope"], "invalid_argument", "a button the alert hasn't")
        r = await run("alert.choose", ["button": "Cancel"])
        check(model.tabs.contains { $0.id == tab.id }, "Cancel keeps the workflow open")
        r = await until("alert.inspect") { $0["alert"]["title"].string == "Smoke second" && $0["alert"]["shown"].bool == true }
        check(r?["alert"]["title"].string == "Smoke second" && r?["queued"].number == 0 && titles(r) == ["OK"],
              "then the second shows")
        r = await run("alert.choose", ["button": "OK"])
        check(r?["alert"] == .null, "OK takes it down")
        var cancelled = false
        model.alerts.confirm("Smoke confirm", actions: [AlertAction(label: "Go"), .cancel { cancelled = true }])
        r = await until("alert.inspect") { $0["alert"]["shown"].bool == true }
        check(r?["alert"]["kind"].string == "confirm" && titles(r) == ["Go", "Cancel"] && window.confirmShown,
              "a confirmation is up as a dialog")
        // The tree took it down with no answer on its way (a click outside): its Cancel runs.
        window.confirmShown = false
        await settle(0.5)
        r = await run("alert.inspect", .object([:]))
        check(r?["alert"] == .null && cancelled, "closed by the tree, it is gone and its Cancel ran")

        // MARK: Save As, into a new folder of the library

        await settle(0.4)
        r = await run("file.saveAs", ["id": .string(tab.id.uuidString)])
        check(r?["shown"].bool == true && r?["mode"].string == "save" && r?["roots"].array == ["Workflows"]
              && r?["crumbs"].array == ["Workflows"] && r?["name"].string == "Smoke Alert" && r?["canCommit"].bool == true,
              "Save As shows the picker on the library, named after the workflow")
        check(MainWindowStore.shared.model.alertShown == false && FilePickerStore.shared.model.shown, "the window's tree has it up")
        if let i = await run("filePicker.inspect", .object([:])) {
            check(i["shown"].bool == true && i["mode"].string == "save" && i["folder"].string == library.path, "filePicker.inspect reports it, on the library's folder")
        }
        await refuses("file.open", .object([:]), "invalid_state", "while the picker is up")
        r = await run("filePicker.newFolder", ["name": "Smoke Folder"])
        let folder = library.appendingPathComponent("Smoke Folder", isDirectory: true)
        check(r?["crumbs"].array == ["Workflows", "Smoke Folder"] && FileManager.default.fileExists(atPath: folder.path),
              "New Folder makes it and goes in")
        r = await run("filePicker.folder", ["depth": 0])
        check(r?["crumbs"].array == ["Workflows"] && names(r).contains("Smoke Folder")
              && r?["entries"].array?.first?["folder"].bool == true, "a breadcrumb goes back up; folders come first")
        r = await run("filePicker.folder", ["name": "Smoke Folder"])
        check(r?["crumbs"].array == ["Workflows", "Smoke Folder"] && names(r).isEmpty, "a folder's double click goes in")
        r = await run("filePicker.name", ["name": "Smoke Saved"])
        check(r?["canCommit"].bool == true, "a name is typed")
        r = await run("filePicker.choose", .object([:]))
        let saved = folder.appendingPathComponent("Smoke Saved.json")
        check(r?["shown"].bool == false && FileManager.default.fileExists(atPath: saved.path)
              && tab.fileURL?.standardizedFileURL == saved.standardizedFileURL && !tab.isDirty,
              "Save saves it there, with the extension (\(tab.fileURL?.path ?? "unsaved"), shown \(r?["shown"].bool.map(String.init) ?? "?"))")
        await settle(0.4)
        r = await run("file.saveAs", ["id": .string(tab.id.uuidString)])
        check(r?["crumbs"].array == ["Workflows", "Smoke Folder"] && names(r) == ["Smoke Saved.json"],
              "Save As again opens in its folder (\(r?["crumbs"].array ?? []), \(names(r)))")
        _ = await run("filePicker.name", ["name": "Smoke Saved"])
        r = await run("filePicker.choose", .object([:]))
        check(r?["replace"]["title"].string == "“Smoke Saved.json” already exists. Replace it?" && r?["shown"].bool == true,
              "a name that is there asks before replacing")
        await refuses("filePicker.choose", .object([:]), "invalid_argument", "the Replace question without an answer")
        r = await run("filePicker.choose", ["replace": false])
        check(r?["replace"] == .null && r?["shown"].bool == true, "Cancel keeps the picker up")
        _ = await run("filePicker.choose", .object([:]))
        r = await run("filePicker.choose", ["replace": true])
        check(r?["shown"].bool == false && tab.fileURL?.standardizedFileURL == saved.standardizedFileURL, "Replace saves over it")

        // MARK: Don't Save

        await settle(0.4)
        if let te = model.firstNode(ofType: "TextEncode") {
            model.activate(tab.id)
            model.setLiteral(.string("dirty again"), node: te.id, input: "prompt", undoManager: model.activeUndoManager)
        }
        _ = await run("workflows.close", ["id": .string(tab.id.uuidString)])
        r = await until("alert.inspect") { $0["alert"]["shown"].bool == true }
        _ = await run("alert.choose", ["button": "Don't Save"])
        await settle()
        check(!model.tabs.contains { $0.id == tab.id }, "Don't Save closes the workflow")

        // MARK: File ▸ Open

        await settle(0.4)
        r = await run("file.open", .object([:]))
        check(r?["shown"].bool == true && r?["mode"].string == "open" && r?["multiple"].bool == true
              && r?["roots"].array == ["Workflows", "Output"] && names(r).contains("Smoke Folder"),
              "File ▸ Open… lists the library, and Output beside it")
        await refuses("filePicker.choose", .object([:]), "invalid_state", "with nothing chosen")
        await refuses("filePicker.name", ["name": "x"], "invalid_state", "in an Open picker")
        r = await run("filePicker.root", ["root": "Output"])
        check(r?["root"].string == "Output" && r?["crumbs"].array == ["Output"], "the location picker shows Output")
        r = await run("filePicker.root", ["root": "Workflows"])
        _ = await run("filePicker.folder", ["name": "Smoke Folder"])
        r = await run("filePicker.select", ["name": "Smoke Saved.json"])
        check(r?["selection"].array?.count == 1 && r?["canCommit"].bool == true, "a click chooses the file")
        let before = model.tabs.count
        r = await run("filePicker.choose", .object([:]))
        await settle()
        check(r?["shown"].bool == false && model.tabs.count == before + 1
              && model.active.fileURL?.standardizedFileURL == saved.standardizedFileURL, "Open opens it as a workflow")
        model.closeTab(model.active.id)

        // Cancel, and the sheet closed by the tree (Escape).
        await settle(0.4)
        _ = await run("file.open", .object([:]))
        r = await run("filePicker.cancel", .object([:]))
        check(r?["shown"].bool == false && !FilePickerStore.shared.model.shown, "Cancel takes the picker down")
        await settle(0.4)
        _ = await run("file.open", .object([:]))
        FilePickerStore.shared.model.shown = false
        await settle()
        check(!FilePickerBridge.shared.isShown, "closed by the tree (Escape), the picker is gone")
        try? FileManager.default.removeItem(at: folder)
    }
}
