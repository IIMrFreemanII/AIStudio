import AIStudioLibrary
import AppKit
import UniformTypeIdentifiers

// The open workflows' rows are MetalGraphics now (`WorkflowsPanel`); what closes and saves them stays here.

/// Closing and saving open workflows, shared by the Workflows panel and the menus. Questions go through the window's
/// alerts and file picker (its tree's), so they finish later: `then` runs once the tab is closed or saved.
@MainActor
package enum TabCommands {
    /// Closes a tab, asking first when it has unsaved changes.
    package static func close(_ doc: WorkflowDocument, model: AppModel, then: (() -> Void)? = nil) {
        guard doc.isDirty else { model.closeTab(doc.id); then?(); return }
        model.activate(doc.id)
        model.alerts.alert("Save changes to “\(doc.name)”?", message: "Your changes are lost if you don't save them.",
                           actions: [
                               AlertAction(label: "Save") {
                                   save(doc, model: model) { saved in
                                       if saved { model.closeTab(doc.id); then?() }
                                   }
                               },
                               .destructive("Don't Save") { model.closeTab(doc.id); then?() },
                               .cancel(),
                           ])
    }

    /// Closes tabs one after another (each dirty one asks); stops at the first Cancel.
    package static func close(_ docs: [WorkflowDocument], model: AppModel) {
        guard let first = docs.first else { return }
        close(first, model: model) { close(Array(docs.dropFirst()), model: model) }
    }

    /// ⌘S: in place, or asks for a name (in the workflows folder) the first time.
    static func save(_ doc: WorkflowDocument, model: AppModel, then: ((Bool) -> Void)? = nil) {
        // Saved first: `then?(…)` alone would skip its argument when `then` is nil.
        if let url = doc.fileURL { let saved = model.save(doc, to: url); then?(saved); return }
        saveAs(doc, model: model, then: then)
    }

    /// Save As: a name and a folder in the workflow library, or anywhere through Finder.
    static func saveAs(_ doc: WorkflowDocument, model: AppModel, then: ((Bool) -> Void)? = nil) {
        model.chooseFile(
            title: "Save Workflow",
            message: "Workflows are kept in the library; subfolders are fine.",
            roots: [FilePickerRoot(title: "Workflows", url: model.library.workflows)],
            mode: .save(name: doc.name, type: .json),
            startIn: doc.fileURL?.deletingLastPathComponent(),
            finder: {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.directoryURL = doc.fileURL?.deletingLastPathComponent() ?? model.library.workflows
                panel.nameFieldStringValue = doc.name + ".json"
                return panel.runModal() == .OK ? panel.url.map { [$0] } : nil
            },
            onChoose: { urls in
                guard let url = urls.first else { return }
                let saved = model.save(doc, to: url)
                then?(saved)
            })
    }
}
