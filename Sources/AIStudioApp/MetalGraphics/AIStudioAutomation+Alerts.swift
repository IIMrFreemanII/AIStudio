import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The main window's alerts and in-app file picker (docs/Automation.md ▸ Alerts and the file picker), on the paths
/// their controls take: a button's answer goes through the window's store, as its click does; the picker's buttons,
/// rows and fields through `FilePickerStore`'s requests and the panel's model.
extension AIStudioAutomation {
    static var alertCommands: [String: AutomationHost.Command] {
        [
            "alert.inspect": { _ in try alertInspect() },
            "alert.choose": { a in
                let model = try ready()
                guard let alert = model.windowAlerts.pending else {
                    throw AutomationError("invalid_state", "No alert is up in the main window.")
                }
                guard let label = a["button"].string, let i = alert.buttons.firstIndex(where: { $0.label == label }) else {
                    throw AutomationError("invalid_argument", "button is one of: \(alert.buttons.map(\.label).joined(separator: ", ")).")
                }
                // As the button's click: the window's store asks main to answer it.
                MainWindowStore.shared.request(.answerAlert(id: alert.id, button: i))
                for _ in 0..<40 where model.windowAlerts.pending?.id == alert.id { try await Task.sleep(for: .milliseconds(25)) }
                return try alertInspect()
            },
            "file.open": { _ in
                let model = try ready()
                try did(!FilePickerBridge.shared.isShown, "The file picker is already up (filePicker.cancel closes it).")
                AIStudioMenuBar.openPanel(model: model)
                return try await filePickerSettled()
            },
            "file.saveAs": { a in
                let model = try ready()
                try did(!FilePickerBridge.shared.isShown, "The file picker is already up (filePicker.cancel closes it).")
                let doc: WorkflowDocument
                if let id = a["id"].string {
                    guard let d = model.tabs.first(where: { $0.id.uuidString == id }) else {
                        throw AutomationError("not_found", "No open workflow with that id (workflows.inspect lists them).")
                    }
                    doc = d
                } else {
                    doc = model.active
                }
                TabCommands.saveAs(doc, model: model)
                return try await filePickerSettled()
            },
            "filePicker.inspect": { _ in try filePickerInspect() },
            "filePicker.root": { a in
                let bridge = try filePickerOpen()
                let m = FilePickerStore.shared.model
                // As the segmented picker's click: its selection, by the root's title or place.
                let index: Int?
                if let title = a["root"].string { index = m.rootTitles.firstIndex(of: title) } else { index = a["root"].number.map { Int($0) } }
                guard let i = index, m.rootTitles.indices.contains(i) else {
                    throw AutomationError("invalid_argument", "root is one of: \(m.rootTitles.joined(separator: ", ")).")
                }
                m.root = String(i)
                bridge.fieldsChanged()
                return try await filePickerSettled()
            },
            "filePicker.folder": { a in
                let bridge = try filePickerOpen()
                if let depth = a["depth"].number {
                    // A breadcrumb's click: back up to it (0 is the root).
                    bridge.perform(.crumb(Int(depth)))
                } else if let name = a["name"].string {
                    // A folder's double click.
                    guard let e = bridge.state.entries.first(where: { $0.folder && $0.name == name }) else {
                        throw AutomationError("not_found", "No folder named \(name) here (filePicker.inspect lists them).")
                    }
                    bridge.perform(.open(e.path))
                } else {
                    throw AutomationError("invalid_argument", "filePicker.folder needs name (a folder listed) or depth (a breadcrumb).")
                }
                return try await filePickerSettled()
            },
            "filePicker.select": { a in
                let bridge = try filePickerOpen()
                let names = a["names"].array?.compactMap(\.string) ?? a["name"].string.map { [$0] } ?? []
                guard !names.isEmpty else { throw AutomationError("invalid_argument", "filePicker.select needs name or names.") }
                let state = bridge.state
                guard names.count == 1 || state.multiple else {
                    throw AutomationError("invalid_argument", "This picker takes one file.")
                }
                // A click on the first, ⌘-clicks on the rest.
                for (i, name) in names.enumerated() {
                    guard let e = state.entries.first(where: { $0.name == name }) else {
                        throw AutomationError("not_found", "Nothing named \(name) here (filePicker.inspect lists the entries).")
                    }
                    bridge.perform(.select(e.path, toggle: i > 0))
                }
                return try await filePickerSettled()
            },
            "filePicker.name": { a in
                let bridge = try filePickerOpen()
                let m = FilePickerStore.shared.model
                try did(m.save, "Only Save As has a name field.")
                guard let name = a["name"].string else { throw AutomationError("invalid_argument", "filePicker.name needs name.") }
                m.name = name  // typed in the Save As field
                bridge.fieldsChanged()
                return try await filePickerSettled()
            },
            "filePicker.newFolder": { a in
                let bridge = try filePickerOpen()
                let m = FilePickerStore.shared.model
                try did(m.save, "Only Save As makes folders.")
                guard let name = a["name"].string, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AutomationError("invalid_argument", "filePicker.newFolder needs name.")
                }
                // New Folder, its field typed, then Create.
                bridge.perform(.newFolder)
                m.newFolderName = name
                bridge.perform(.createFolder)
                return try await filePickerSettled()
            },
            "filePicker.choose": { a in
                let bridge = try filePickerOpen()
                let m = FilePickerStore.shared.model
                if m.replaceShown {
                    // The "Replace?" alert over the picker: Replace, or Cancel.
                    guard let answer = a["replace"].bool else {
                        throw AutomationError("invalid_argument", "“\(m.replaceTitle)”: answer with replace true or false.")
                    }
                    if answer { bridge.perform(.replace) } else { m.replaceShown = false }
                } else {
                    try did(m.canCommit, m.save ? "Type a name first (filePicker.name)." : "Choose a file first (filePicker.select).")
                    bridge.perform(.commit)  // Open or Save
                }
                return try await filePickerSettled()
            },
            "filePicker.cancel": { _ in
                let bridge = try filePickerOpen()
                bridge.perform(.cancel)
                return try await filePickerSettled()
            },
        ]
    }

    static func alertInspect() throws -> AutomationValue {
        let model = try ready()
        let alerts = model.windowAlerts
        guard let alert = alerts.pending else { return ["alert": .null, "queued": .number(Double(alerts.queued))] }
        return [
            "alert": [
                "title": .string(alert.title),
                "message": .string(alert.message),
                "kind": .string(alert.confirm ? "confirm" : "alert"),
                "buttons": .array(alert.buttons.map { ["label": .string($0.label), "role": .string($0.role)] }),
                "shown": .bool(MainWindowStore.shared.model.alertShown || MainWindowStore.shared.model.confirmShown),
            ],
            "queued": .number(Double(alerts.queued)),
        ]
    }

    private static func filePickerOpen() throws -> FilePickerBridge {
        _ = try ready()
        let bridge = FilePickerBridge.shared
        try did(bridge.isShown, "The file picker is not up: file.open, file.saveAs or an inspector's Choose… opens it.")
        return bridge
    }

    private static func filePickerSettled() async throws -> AutomationValue {
        for _ in 0..<80 where !FilePickerBridge.shared.settled { try await Task.sleep(for: .milliseconds(25)) }
        try await Task.sleep(for: .milliseconds(30))
        return try filePickerInspect()
    }

    static func filePickerInspect() throws -> AutomationValue {
        _ = try ready()
        let bridge = FilePickerBridge.shared
        let m = FilePickerStore.shared.model
        guard bridge.isShown else { return ["shown": .bool(false)] }
        let s = bridge.state
        return [
            "shown": .bool(true),
            "title": .string(m.title),
            "message": .string(m.message),
            "mode": .string(m.save ? "save" : "open"),
            "multiple": .bool(s.multiple),
            "types": .array(s.types.map(AutomationValue.string)),
            "roots": .array(m.rootTitles.map(AutomationValue.string)),
            "root": .string(m.rootTitles.indices.contains(Int(m.root) ?? -1) ? m.rootTitles[Int(m.root) ?? 0] : ""),
            "folder": s.folder.map { .string($0.path) } ?? .null,
            "crumbs": .array(s.crumbs.map(AutomationValue.string)),
            "entries": .array(s.entries.map {
                ["name": .string($0.name), "path": .string($0.path), "folder": .bool($0.folder), "selected": .bool($0.selected)]
            }),
            "imagesOnly": .bool(m.imagesOnly),
            "selection": .array(s.selection.map(AutomationValue.string)),
            "name": .string(m.name),
            "newFolder": .bool(m.newFolderShown),
            "canCommit": .bool(m.canCommit),
            "replace": m.replaceShown ? ["title": .string(m.replaceTitle), "message": .string(m.replaceMessage)] : .null,
            "settled": .bool(bridge.settled),
        ]
    }
}
