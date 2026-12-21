import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import Objects3D
import Viewer3D

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The 3D Objects studio's commands (docs/Automation.md ▸ 3D Objects), on the paths its controls take: the panel's
/// rows, the workspace's tools, bars, forms and panel. Make 3D, Redo Texture and Make Views show the object's cost
/// sheet first (`gate.*`); nothing paid runs until its Run. The viewer itself is `viewer3d.*` (viewer `object`).
extension AIStudioAutomation {
    static var objects3DCommands: [String: AutomationHost.Command] {
        [
            "object3d.inspect": { _ in try objects3DInspect() },
            "object3d.new": { a in
                let bridge = try objects3DBridge()
                if let path = a["model"].string {
                    // A model viewer's Open as 3D Object: a new object with the GLB as v1 (a USDZ beside it lands
                    // without the GPU server).
                    let url = URL(fileURLWithPath: path)
                    try did(FileManager.default.fileExists(atPath: url.path) && url.pathExtension.lowercased() == "glb", "model is a .glb's path.")
                    _ = bridge.objects?.openModelAsObject3D(url, title: nil)
                    return try await objects3DSettled()
                }
                // File ▸ New 3D Object, as the user makes one.
                if let (menu, index) = menuItem(titled: "New 3D Object") {
                    NSApp.activate(ignoringOtherApps: true)
                    menu.performActionForItem(at: index)
                } else {
                    bridge.perform(.newObject)
                }
                return try await objects3DSettled()
            },
            "object3d.open": { a in
                let bridge = try objects3DBridge()
                guard let id = a["id"].string, UUID(uuidString: id) != nil else {
                    throw AutomationError("invalid_argument", "This command needs id, an object's id from object3d.inspect.")
                }
                if a["close"].bool == true {
                    // The row's menu: Close.
                    try did(bridge.perform(.close(id)), "That object is not open.")
                } else {
                    // A click on its row in the 3D Objects panel.
                    try did(bridge.perform(.open(id)), "No object with that id (object3d.inspect lists them).")
                }
                return try await objects3DSettled()
            },
            "object3d.trash": { a in
                let bridge = try objects3DBridge()
                if a["confirm"].bool == true {
                    // The alert's Move to Trash.
                    try did(bridge.perform(.confirmTrash), "Nothing is being asked about (object3d.trash with id first).")
                } else if a["cancel"].bool == true {
                    try did(Objects3DStore.shared.panel.trashShown, "Nothing is being asked about.")
                    Objects3DStore.shared.panel.trashShown = false
                } else {
                    // The row's menu: Move to Trash… (asks first).
                    guard let id = a["id"].string else { throw AutomationError("invalid_argument", "object3d.trash needs id, or confirm or cancel.") }
                    try did(bridge.perform(.trash(id)), "No object with that id.")
                }
                return try await objects3DSettled()
            },
            "object3d.version": { a in
                let bridge = try objects3DBridge()
                try did(bridge.doc != nil, "No 3D object is in front (object3d.open).")
                guard let n = a["number"].number else { throw AutomationError("invalid_argument", "object3d.version needs number.") }
                // A click on the version's tile in the panel.
                try did(bridge.perform(.showVersion(Int(n))), "No version \(Int(n)) (object3d.inspect lists them).")
                return try await objects3DSettled()
            },
            "object3d.compare": { a in
                let bridge = try objects3DBridge()
                try did(bridge.doc != nil, "No 3D object is in front (object3d.open).")
                // The Compare menu: a version, or Off (0).
                let n = Int(a["with"].number ?? 0)
                try did(bridge.perform(.compare(n)), "v\(n) is the one shown or not a version.")
                return try await objects3DSettled()
            },
            "object3d.pin": { a in
                let bridge = try objects3DBridge()
                guard let doc = bridge.doc else { throw AutomationError("invalid_state", "No 3D object is in front (object3d.open).") }
                if let on = a["mode"].bool {
                    // The Pin button.
                    if doc.pinMode != on { try did(bridge.perform(.toggle("pin")), "The object has no version yet.") }
                }
                if let p = a["add"].array?.compactMap(\.number), p.count == 3 {
                    // A click on the model in Pin mode: the surface's point and normal.
                    try did(doc.pinMode, "Turn Pin on first (mode: true).")
                    let n = a["normal"].array?.compactMap(\.number) ?? [0, 1, 0]
                    _ = bridge.objects?.addPin(position: p, normal: n.count == 3 ? n : [0, 1, 0], to: doc)
                }
                if let id = a["id"].string {
                    if let note = a["note"].string {
                        // The pin's field, typed and Return.
                        guard let item: Object3DPinItem = Objects3DStore.shared.item("pin:" + id) else {
                            throw AutomationError("not_found", "No pin \(id) on the shown version.")
                        }
                        item.note = note
                        try did(bridge.perform(.pin(id, "note")), "No pin \(id) on the shown version.")
                    }
                    if let resolved = a["resolved"].bool, let pin = doc.project.currentVersion?.pins.first(where: { $0.id.uuidString == id }),
                       pin.resolved != resolved {
                        // Its Resolved checkbox.
                        try did(bridge.perform(.pin(id, "resolve")), "No pin \(id).")
                    }
                    if a["delete"].bool == true {
                        // Its trash button.
                        try did(bridge.perform(.pin(id, "delete")), "No pin \(id).")
                    }
                }
                return try await objects3DSettled()
            },
            "object3d.retopo": { a in
                let bridge = try objects3DBridge()
                guard let doc = bridge.doc else { throw AutomationError("invalid_state", "No 3D object is in front (object3d.open).") }
                if let on = a["mode"].bool, doc.retopoMode != on {
                    // The Retopo button.
                    try did(bridge.perform(.toggle("retopo")), "The object has no version yet.")
                }
                if let what = a["do"].string {
                    // A button or picker of the retopology bar: start:current|autoRemesh|empty, tool:<t>, select:<m>,
                    // stroke:<s>, symmetry:off|x|y|z, xray, merge, delete, undo, redo, makeFace, cancelPoints, endTube,
                    // bridge, dissolveLoop, save, done, discard.
                    try did(bridge.perform(.retopo(what)), "\(what) is off now (object3d.inspect's retopo says why) or not one of the bar's.")
                    if what.hasPrefix("start:") {
                        for _ in 0..<100 where doc.retopoLoading || doc.retopo == nil {
                            try await Task.sleep(for: .milliseconds(100))
                            if doc.error != nil { break }
                        }
                    }
                }
                return try await objects3DSettled()
            },
            "object3d.press": { a in
                let bridge = try objects3DBridge()
                guard let button = a["button"].string else {
                    throw AutomationError("invalid_argument", "object3d.press needs button (docs/Automation.md ▸ 3D Objects lists them).")
                }
                guard let action = objectAction(button) else { throw AutomationError("invalid_argument", "\(button) is not one of the workspace's buttons.") }
                try did(bridge.perform(action), "\(button) is off now (object3d.inspect says why).")
                return try await objects3DSettled()
            },
            "object3d.set": { a in
                let bridge = try objects3DBridge()
                try did(bridge.doc != nil, "No 3D object is in front (object3d.open).")
                guard let fields = a["fields"].object else { throw AutomationError("invalid_argument", "object3d.set needs fields.") }
                let ws = Objects3DStore.shared.workspace
                for (key, value) in fields {
                    // A field typed, a picker or a switch set, as its control does.
                    switch key {
                    case "brief": ws.brief = value.string ?? ws.brief
                    case "name":
                        ws.draftName = value.string ?? ws.name
                        _ = bridge.perform(.rename)
                    case "viewMode": ws.viewMode = value.string ?? ws.viewMode
                    case "multiView": ws.multiView = value.bool ?? ws.multiView
                    case "adjustSize": ws.adjustSize = value.string ?? value.number.map { String($0) } ?? ws.adjustSize
                    case "adjustFaces": ws.adjustFaces = value.string ?? value.number.map { String(Int($0)) } ?? ws.adjustFaces
                    case "adjustPivot": ws.adjustPivot = value.string ?? ws.adjustPivot
                    case "adjustAxis": _ = bridge.perform(.adjustAxis(value.string ?? "height"))
                    case "quadsTarget": ws.quadsTarget = value.string ?? value.number.map { String(Int($0)) } ?? ws.quadsTarget
                    case "quadsSymmetry": ws.quadsSymmetry = value.string ?? ws.quadsSymmetry
                    case "quadsHardSurface": ws.quadsHardSurface = value.bool ?? ws.quadsHardSurface
                    case "quadsNormalMap": ws.quadsNormalMap = value.bool ?? ws.quadsNormalMap
                    case "makeFaces": ws.makeFaces = value.string ?? value.number.map { String(Int($0)) } ?? ws.makeFaces
                    case "makeTexture": ws.makeTexture = value.bool ?? ws.makeTexture
                    case "detailMore": ws.detailMore = (value.bool ?? true) ? "more" : "less"
                    case "detailSize": ws.detailSize = value.string ?? ws.detailSize
                    case "viewsMethod": ws.viewsMethod = value.string ?? ws.viewsMethod
                    case "askOver": _ = bridge.perform(.askOver(value.number.map { String($0) } ?? value.string ?? ""))
                    default: throw AutomationError("invalid_argument", "\(key) is not a field of the workspace's.")
                    }
                }
                bridge.fieldsChanged()
                return try await objects3DSettled()
            },
        ]
    }

    /// The workspace's buttons by name: the tools, the forms' buttons, the bars' and the panel's.
    static func objectAction(_ name: String) -> Objects3DAction? {
        switch name {
        case "pin": .toggle("pin")
        case "loops": .toggle("guide")
        case "detail": .toggle("detail")
        case "retopo": .toggle("retopo")
        case "adjust": .openAdjust
        case "applyAdjust": .applyAdjust
        case "quads": .openQuads
        case "remesh": .remesh
        case "make": .openMake("make")
        case "makeEmpty": .openMake("empty")
        case "retexture": .openMake("retexture")
        case "runMake": .make
        case "makeViews": .openMakeViews
        case "runMakeViews": .makeViews
        case "askFixPins": .askFixPins
        case "stop": .stopJob
        case "dismissError": .dismissError
        case "toggleChat": .toggleChat
        default:
            if name.hasPrefix("pivot:") { .pivot(String(name.dropFirst(6))) }
            else if name.hasPrefix("lighting:") { .lighting(String(name.dropFirst(9))) }
            else if name.hasPrefix("view:") { .viewMode(String(name.dropFirst(5))) }
            else if name.hasPrefix("guide:") { .guide(String(name.dropFirst(6))) }
            else if name.hasPrefix("detail:") { .detail(String(name.dropFirst(7))) }
            else if name.hasPrefix("chooseConcept:") { .chooseConcept(String(name.dropFirst(14))) }
            else if name.hasPrefix("useAsConcept:") { .picture(String(name.dropFirst(13)), "useAsConcept") }
            else if name.hasPrefix("removePicture:") { .picture(String(name.dropFirst(14)), "remove") }
            else if name.hasPrefix("useConceptAsFront") { .view("front", "useConcept") }
            else if name.hasPrefix("removeView:") { .view(String(name.dropFirst(11)), "remove") }
            else { nil }
        }
    }

    static func objects3DBridge() throws -> Objects3DBridge {
        guard let bridge = Objects3DBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func objects3DSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(100))
        return try objects3DInspect()
    }

    /// The panel's objects, and the object in front as its workspace shows it: its versions, pictures, views, pins,
    /// modes, the forms open, the retopology bar, the job, the error and the cost sheet.
    static func objects3DInspect() throws -> AutomationValue {
        let bridge = try objects3DBridge()
        let store = Objects3DStore.shared
        let ws = store.workspace
        let rows: [AutomationValue] = store.ids("objects").compactMap { id in
            guard let r: Object3DRowItem = store.item(id) else { return nil }
            return ["id": .string(id), "name": .string(r.name), "detail": .string(r.detail), "open": .bool(r.open), "active": .bool(r.active)]
        }
        var out: [String: AutomationValue] = [
            "objects": .array(rows),
            "trash": store.panel.trashShown ? .string(store.panel.trashTitle) : .null,
            "object": .null,
        ]
        guard let doc = bridge.doc else { return .object(out) }
        let p = doc.project
        let versions: [AutomationValue] = p.versions.map { v in
            ["number": .number(Double(v.number)), "note": .string(v.note), "origin": .string(v.origin.rawValue),
             "current": .bool(v.number == p.current), "pins": .number(Double(v.pins.count))]
        }
        func pictures(_ list: [Object3DPicture]) -> AutomationValue {
            .array(list.map { ["id": .string($0.id.uuidString), "file": .string($0.file), "chosen": .bool(p.chosenConcept == $0.id)] })
        }
        let pins: [AutomationValue] = (p.currentVersion?.pins ?? []).map { pin in
            ["id": .string(pin.id.uuidString), "note": .string(pin.note), "resolved": .bool(pin.resolved)]
        }
        let views: [AutomationValue] = p.views.map { ["side": .string($0.side.rawValue), "method": .string($0.method.rawValue)] }
        var object: [String: AutomationValue] = [
            "id": .string(doc.id.uuidString), "name": .string(p.name), "brief": .string(p.brief),
            "versions": .array(versions), "current": p.currentVersion.map { .number(Double($0.number)) } ?? .null,
            "compare": doc.compareWith.map { .number(Double($0)) } ?? .null,
            "references": pictures(p.references), "concepts": pictures(p.concepts), "views": .array(views),
            "multiView": .bool(p.multiView), "pins": .array(pins),
            "modes": ["pin": .bool(doc.pinMode), "guide": .bool(doc.guideMode), "detail": .bool(doc.detailMode), "retopo": .bool(doc.retopoMode)],
            "viewMode": .string(doc.viewMode.rawValue), "chat": ws.chatID.isEmpty ? .null : .string(ws.chatID),
            "chatHidden": .bool(ws.chatHidden), "askOver": .string(ws.askOverTitle),
            "busy": .bool(doc.isBusy), "job": doc.job.map { .string($0.title) } ?? .null, "error": doc.error.map { .string($0) } ?? .null,
            "gate": .bool(bridge.gateOpen), "guideDraft": .number(Double(doc.guideDraft.count)),
            "guides": .number(Double(ws.guideCount)), "stamps": .number(Double(ws.detailCount)),
            "caption": .string(ws.caption),
            "forms": ["adjust": .bool(ws.adjustShown), "quads": .bool(ws.quadsShown),
                      "make": .bool(ws.makeShown || ws.makeEmptyShown || ws.retextureShown), "makeViews": .bool(ws.makeViewsShown),
                      "adjustSummary": .string(ws.adjustSummary), "adjustCanApply": .bool(ws.adjustCanApply),
                      "quadsCanRemesh": .bool(ws.quadsCanRemesh)],
        ]
        if doc.retopoMode {
            object["retopo"] = ["state": .string(ws.retopoState), "status": .string(ws.retopoStatus), "tool": .string(ws.retopoTool),
                                "select": .string(ws.retopoSelect), "stroke": .string(ws.retopoStroke), "symmetry": .string(ws.retopoSymmetryTitle),
                                "xray": .bool(ws.retopoXray), "edits": .number(Double(ws.retopoEdits)), "canSave": .bool(ws.retopoCanSave),
                                "canUndo": .bool(ws.retopoCanUndo), "selected": .number(Double(ws.retopoSelected))]
        }
        out["object"] = .object(object)
        return .object(out)
    }
}
