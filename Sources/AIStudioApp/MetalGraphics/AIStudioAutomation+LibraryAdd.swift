import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Add from Link and Add LoRA File's commands (docs/Automation.md ▸ Add from Link), on the paths the sheet's controls
/// take. `models.addFromLink`, `models.addFile` and the inspector's LoRA rows open it.
extension AIStudioAutomation {
    static var libraryAddCommands: [String: AutomationHost.Command] {
        [
            "libraryAdd.inspect": { _ in try libraryAddInspect() },
            "libraryAdd.set": { a in
                _ = try libraryAddOpen()
                let m = LibraryAddStore.shared.model
                // Typed in the link and name fields, a family chosen in its menu, a target's switch flipped.
                if let link = a["link"].string {
                    guard !m.isFile else { throw AutomationError("invalid_argument", "A file has no link.") }
                    m.link = link
                }
                if let name = a["name"].string { m.name = name }
                if let family = a["family"].string {
                    guard m.families.contains(where: { $0.id == family }) else {
                        throw AutomationError("invalid_argument", "family is one of \(m.families.map(\.id).filter { !$0.isEmpty }.joined(separator: ", ")), or empty for none.")
                    }
                    LibraryAddBridge.current?.perform(.family(family))
                }
                if let targets = a["targets"].object {
                    for (id, on) in targets {
                        guard let t = LibraryAddStore.shared.target(id), let on = on.bool else {
                            throw AutomationError("not_found", "targets: \(id) is not a target (see libraryAdd.inspect).")
                        }
                        guard t.enabled else { throw AutomationError("invalid_argument", "\(t.name) can't be changed: \(t.note)") }
                        t.on = on
                    }
                }
                return try await libraryAddSettled()
            },
            "libraryAdd.lookUp": { _ in
                let bridge = try libraryAddOpen()
                let m = LibraryAddStore.shared.model
                guard !m.isFile, !m.link.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AutomationError("invalid_argument", "Type a link first (libraryAdd.set link).")
                }
                bridge.resolve()
                for _ in 0..<300 where m.lookup == "looking" { try await Task.sleep(for: .milliseconds(100)) }
                return try libraryAddInspect()
            },
            "libraryAdd.add": { _ in
                let bridge = try libraryAddOpen()
                let m = LibraryAddStore.shared.model
                guard m.showDetails, m.canAdd, !m.name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AutomationError("invalid_argument", "Add is off: \(m.warning.isEmpty ? "look the link up, name it and pick a target" : m.warning)")
                }
                bridge.add()
                return try await libraryAddSettled()
            },
            "libraryAdd.cancel": { _ in
                let bridge = try libraryAddOpen()
                bridge.perform(.cancel)
                return try await libraryAddSettled()
            },
        ]
    }

    private static func libraryAddOpen() throws -> LibraryAddBridge {
        guard let bridge = LibraryAddBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        bridge.mirror()  // a request made a moment ago
        let m = LibraryAddStore.shared.model
        guard m.mainShown || m.modelsShown else {
            throw AutomationError("not_ready", "The Add sheet is not open: models.addFromLink, models.addFile or a LoRA row's Add opens it.")
        }
        return bridge
    }

    private static func libraryAddSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try libraryAddInspect()
    }

    static func libraryAddInspect() throws -> AutomationValue {
        _ = try ready()
        LibraryAddBridge.current?.mirror()
        let store = LibraryAddStore.shared
        let m = store.model
        let window = m.mainShown ? "main" : m.modelsShown ? "models" : ""
        return [
            "shown": .bool(!window.isEmpty),
            "window": .string(window),
            "title": .string(m.title),
            "file": m.isFile ? ["name": .string(m.fileName), "size": .string(m.fileSize)] : .null,
            "link": .string(m.link),
            "lookup": .string(m.lookup),
            "failure": .string(m.failure),
            "found": m.lookup == "found"
                ? ["title": .string(m.cardTitle), "detail": .string(m.cardDetail), "base": .string(m.cardBase),
                   "trigger": .string(m.cardTrigger), "existing": .string(m.existingNote)] : .null,
            "name": .string(m.name),
            "family": .string(m.family),
            "families": .array(m.families.map { ["id": .string($0.id), "title": .string($0.title)] }),
            "targets": .array(store.targetRows.compactMap { store.target($0.id) }.map {
                ["id": .string($0.id), "name": .string($0.name), "on": .bool($0.on), "enabled": .bool($0.enabled),
                 "note": .string($0.note)]
            }),
            "warning": .string(m.warning),
            "canAdd": .bool(m.showDetails && m.canAdd && !m.name.trimmingCharacters(in: .whitespaces).isEmpty),
            "addTitle": .string(m.addTitle),
        ]
    }
}
