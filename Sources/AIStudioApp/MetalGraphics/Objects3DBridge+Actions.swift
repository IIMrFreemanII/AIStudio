import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import Object3DChats
import Objects3D
import Retopo
import RetopoIO
import Viewer3D

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// What the 3D Objects panel and workspace ask, done through `Objects3DModel`'s and the document's own calls, as the
/// SwiftUI views did; and the forms (Adjust, Quads, Make, Make Views), filled when they open and read back as typed.
extension Objects3DBridge {
    @discardableResult package func perform(_ action: Objects3DAction) -> Bool {
        guard self.objects != nil else { return false }
        var done = false
        self.write { done = self.apply(action) }
        self.scheduleMirror()
        return done
    }

    private func apply(_ action: Objects3DAction) -> Bool {
        guard let objects else { return false }
        switch action {
        case .newObject:
            objects.newObject3D()
            return true
        case .revealFolder:
            NSWorkspace.shared.open(objects.host.library.objects)
            return true
        case .open(let id):
            guard let id = UUID(uuidString: id), objects.objectSummaries.contains(where: { $0.id == id }) else { return false }
            objects.openObject3D(id)
            return true
        case .close(let id):
            guard let id = UUID(uuidString: id), objects.objects.contains(where: { $0.id == id }) else { return false }
            objects.closeObject3D(id)
            return true
        case .reveal(let id):
            guard let id = UUID(uuidString: id) else { return false }
            Object3DFiles.reveal(objects.objectStore.file(id))
            return true
        case .trash(let id):
            guard let id = UUID(uuidString: id), let o = objects.objectSummaries.first(where: { $0.id == id }) else { return false }
            self.trashID = id
            put(self.store.panel, \.trashTitle, o.name)
            put(self.store.panel, \.trashShown, true)
            return true
        case .confirmTrash:
            guard let id = self.trashID else { return false }
            self.trashID = nil
            put(self.store.panel, \.trashShown, false)
            objects.deleteObject3D(id)
            return true
        case .fieldsChanged:
            self.treeChanged()
            return true
        default:
            break
        }
        guard let doc else { return false }
        switch action {
        // The shell
        case .toggleChat:
            self.ws.chatHidden.toggle()
            return true
        case .rename:
            let name = self.ws.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
            put(self.ws, \.renaming, false)
            guard !name.isEmpty else { return false }
            objects.renameObject3D(doc, to: name)
            return true
        case .askOver(let raw):
            guard let usd = Double(raw), ChatsModel.promptAskOverChoices.contains(usd) else { return false }
            AppDefaults.shared.set(usd, forKey: Objects3DModel.objectAskOverKey)
            return true
        case .stopJob:
            guard doc.job != nil else { return false }
            objects.stopObjectJob(doc)
            return true
        case .dismissError:
            doc.error = nil
            return true
        case .runGate: return self.runGate()
        case .cancelGate: return self.cancelGate()
        // The viewer's tools
        case .viewMode(let raw):
            guard let mode = Model3DViewMode(rawValue: raw) else { return false }
            doc.viewMode = mode
            return true
        case .lighting(let entry):
            var l = doc.lighting
            guard l.choose(entry) else { return false }
            doc.lighting = l
            return true
        case .toggle(let mode):
            guard doc.project.currentVersion != nil else { return false }
            switch mode {
            case "pin": doc.pinMode.toggle()
            case "guide": doc.guideMode.toggle()
            case "detail": doc.detailMode.toggle()
            case "retopo": doc.retopoMode.toggle()
            default: return false
            }
            return true
        case .pivot(let pivot):
            guard !doc.isBusy, doc.project.currentVersion != nil else { return false }
            var a = Object3DAdjust()
            a.pivot = pivot
            objects.adjust(doc, a)
            return true
        case .compare(let number):
            if number == 0 { doc.compareWith = nil; return true }
            guard number != doc.project.currentVersion?.number, doc.project.version(number) != nil else { return false }
            doc.compareWith = number
            return true
        case .export(let what):
            guard let v = doc.project.currentVersion else { return false }
            switch what {
            case "glb": Object3DFiles.exportGLB(objects, doc, version: v.number)
            case "obj": Object3DFiles.exportOBJ(objects, doc, version: v.number)
            case "reveal": Object3DFiles.reveal(doc.glbURL(v))
            default: return false
            }
            return true
        case .addPicture:
            for u in Object3DFiles.pickImages(multiple: true) { objects.addConcept(u, to: doc) }
            return true
        case .importGLB:
            guard let u = Object3DFiles.pickGLB() else { return true }
            objects.importModel(u, into: doc)
            return true
        case .openMake(let which):
            guard doc.project.concept != nil || !doc.project.references.isEmpty else { return false }
            self.fillMake(doc)
            put(self.ws, \.makeEmptyShown, which == "empty")
            put(self.ws, \.makeShown, which == "make")
            put(self.ws, \.retextureShown, which == "retexture")
            return true
        case .make:
            guard !doc.isBusy else { return false }
            let retexture = self.ws.retextureShown
            var settings = Object3DMakeSettings()
            settings.faces = Int(self.ws.makeFaces.filter(\.isNumber)) ?? settings.faces
            settings.texture = self.ws.makeTexture
            settings.textureSize = self.ws.makeTextureSize == "4096" ? "4096" : "2048"
            self.closeForms()
            // Through the cost sheet (`gate.*`) when it costs more than Ask over.
            if retexture { objects.retexture(doc, settings: settings) } else { objects.makeModel(doc, settings: settings) }
            return true
        case .openAdjust:
            guard let v = doc.project.currentVersion, !doc.isBusy else { return false }
            put(self.ws, \.adjustAxis, "height")
            put(self.ws, \.adjustSize, Self.cmText(Self.currentCM(v, "height")))
            put(self.ws, \.adjustRotate, [0, 0, 0])
            put(self.ws, \.adjustPivot, "keep")
            put(self.ws, \.adjustFaces, v.faces.map(String.init) ?? "")
            put(self.ws, \.adjustFacesHint, "fewer than \((v.faces ?? 0).formatted())")
            self.formsChanged(doc)
            put(self.ws, \.adjustShown, true)
            return true
        case .adjustAxis(let axis):
            guard let v = doc.project.currentVersion, ["height", "width", "depth", "longest"].contains(axis) else { return false }
            put(self.ws, \.adjustAxis, axis)
            put(self.ws, \.adjustSize, Self.cmText(Self.currentCM(v, axis)))
            self.formsChanged(doc)
            return true
        case .adjustRotate(let axis, let degrees):
            guard (0..<3).contains(axis) else { return false }
            var r = self.ws.adjustRotate
            r[axis] = degrees
            put(self.ws, \.adjustRotate, r)
            self.formsChanged(doc)
            return true
        case .applyAdjust:
            guard let a = self.adjust(doc), !a.isEmpty, !doc.isBusy else { return false }
            put(self.ws, \.adjustShown, false)
            objects.adjust(doc, a)
            return true
        case .openQuads:
            guard doc.project.currentVersion != nil, !doc.isBusy else { return false }
            self.fillQuads(RetopoSettings())
            self.formsChanged(doc)
            put(self.ws, \.quadsShown, true)
            return true
        case .remesh:
            guard let settings = self.quadsSettings(), !doc.isBusy else { return false }
            put(self.ws, \.quadsShown, false)
            objects.remesh(doc, settings)
            return true
        case .drawLoops:
            put(self.ws, \.quadsShown, false)
            doc.guideMode = true
            return true
        case .paintDetail:
            put(self.ws, \.quadsShown, false)
            doc.detailMode = true
            return true
        // The bars
        case .guide(let what): return self.guide(what, doc, objects)
        case .detail(let what): return self.detail(what, doc, objects)
        case .retopo(let what): return self.retopo(what, doc, objects)
        // The object's panel
        case .addReferences:
            objects.addReferences(Object3DFiles.pickImages(multiple: true), to: doc)
            return true
        case .addConcepts:
            for u in Object3DFiles.pickImages(multiple: true) { objects.addConcept(u, to: doc) }
            return true
        case .picture(let id, let what):
            guard let pid = UUID(uuidString: id),
                  let pic = (doc.project.references + doc.project.concepts).first(where: { $0.id == pid }) else { return false }
            switch what {
            case "useAsConcept": objects.useAsConcept(pic, in: doc)
            case "reveal": Object3DFiles.reveal(doc.url(pic.file))
            case "remove": objects.removePicture(pic.id, from: doc)
            default: return false
            }
            return true
        case .chooseConcept(let id):
            guard let pid = UUID(uuidString: id), doc.project.concepts.contains(where: { $0.id == pid }) else { return false }
            objects.chooseConcept(pid, in: doc)
            return true
        case .view(let raw, let what):
            guard let side = Object3DViewSide(rawValue: raw) else { return false }
            switch what {
            case "choose":
                if let url = Object3DFiles.pickImages(multiple: false).first { objects.setOwnView(url, side: side, in: doc) }
            case "useConcept":
                guard side == .front, doc.project.concept != nil else { return false }
                objects.useConceptAsFront(doc)
            case "reveal":
                guard let view = doc.project.view(side) else { return false }
                Object3DFiles.reveal(doc.url(view.file))
            case "remove":
                guard doc.project.view(side) != nil else { return false }
                objects.removeView(side, from: doc)
            default: return false
            }
            return true
        case .openMakeViews:
            guard objects.viewSource(doc) != nil, !doc.isBusy else { return false }
            put(self.ws, \.viewsMethod, "qwen")
            put(self.ws, \.viewsFront, false)
            put(self.ws, \.viewsLeft, true)
            put(self.ws, \.viewsBack, true)
            put(self.ws, \.viewsRight, true)
            self.formsChanged(doc)
            put(self.ws, \.makeViewsShown, true)
            return true
        case .makeViews:
            let sides = Object3DViewSide.allCases.filter { side in
                switch side {
                case .front: self.ws.viewsFront
                case .left: self.ws.viewsLeft
                case .back: self.ws.viewsBack
                case .right: self.ws.viewsRight
                }
            }
            guard !sides.isEmpty, !doc.isBusy, let method = Self.viewMethod(self.ws.viewsMethod) else { return false }
            put(self.ws, \.makeViewsShown, false)
            // Through the cost sheet, as Make 3D.
            objects.makeViews(doc, method: method, sides: sides)
            return true
        case .setMultiView(let on):
            guard !on || !doc.project.sideViews.isEmpty else { return false }
            objects.setMultiView(on, in: doc)
            return true
        case .showVersion(let number):
            guard doc.project.version(number) != nil else { return false }
            objects.showVersion(number, in: doc)
            return true
        case .versionMenu(let number, let what):
            guard let v = doc.project.version(number) else { return false }
            switch what {
            case "show": objects.showVersion(number, in: doc)
            case "compare":
                guard number != doc.project.currentVersion?.number else { return false }
                doc.compareWith = number
            case "export": Object3DFiles.exportGLB(objects, doc, version: number)
            case "reveal": Object3DFiles.reveal(doc.glbURL(v))
            default: return false
            }
            return true
        case .pin(let id, let what):
            guard let pid = UUID(uuidString: id), let pin = doc.project.currentVersion?.pins.first(where: { $0.id == pid }) else { return false }
            switch what {
            case "note":
                if let item: Object3DPinItem = self.store.item("pin:" + id), item.note != pin.note {
                    objects.updatePin(pid, note: item.note, resolved: nil, in: doc)
                }
            case "resolve": objects.updatePin(pid, note: nil, resolved: !pin.resolved, in: doc)
            case "delete": objects.removePin(pid, from: doc)
            default: return false
            }
            return true
        case .askFixPins:
            guard let v = doc.project.currentVersion, objects.host.agentIsBusy(doc) == false,
                  v.pins.contains(where: { !$0.resolved }) else { return false }
            objects.host.askAgent(doc, "Fix the open pins on v\(v.number).")
            return true
        default:
            return false
        }
    }

    // MARK: The bars

    private func guide(_ what: String, _ doc: Object3DDocument, _ objects: Objects3DModel) -> Bool {
        guard doc.guideMode else { return false }
        let n = doc.guideDraft.count
        switch what {
        case "undo":
            guard n > 0 else { return false }
            doc.guideDraft.removeLast()
        case "close", "end":
            guard n >= (what == "close" ? 3 : 2) else { return false }
            objects.addGuide(doc.guideDraft, closed: what == "close", to: doc)
            doc.guideDraft = []
        case "find":
            guard !doc.findingLoops, !doc.isBusy else { return false }
            doc.guideStatus = nil
            Task { @MainActor in
                do { doc.guideStatus = try await objects.findLoops(doc).summary }
                catch { doc.error = error.localizedDescription }
            }
        case "clear":
            let count = doc.project.currentVersion.map { doc.project.guides(of: $0.number).count } ?? 0
            if count > 0 { put(self.ws, \.confirmClearGuides, true) } else if n > 0 { doc.guideDraft = [] } else { return false }
        case "confirmClear":
            put(self.ws, \.confirmClearGuides, false)
            objects.clearGuides(doc)
        case "done":
            doc.guideMode = false
        default:
            return false
        }
        return true
    }

    private func detail(_ what: String, _ doc: Object3DDocument, _ objects: Objects3DModel) -> Bool {
        guard doc.detailMode else { return false }
        let count = doc.project.currentVersion.map { doc.project.density(of: $0.number).count } ?? 0
        switch what {
        case "undo":
            guard count > 0 else { return false }
            objects.undoDetail(doc)
        case "clear":
            guard count > 0 else { return false }
            put(self.ws, \.confirmClearDetail, true)
        case "confirmClear":
            put(self.ws, \.confirmClearDetail, false)
            objects.clearDetail(doc)
        case "more", "less":
            doc.detailMore = what == "more"
        case "done":
            doc.detailMode = false
        default:
            if what.hasPrefix("size:"), let size = Float(what.dropFirst(5)), [0.05, 0.08, 0.15].contains(size) {
                doc.detailSize = size
                return true
            }
            return false
        }
        return true
    }

    private func retopo(_ what: String, _ doc: Object3DDocument, _ objects: Objects3DModel) -> Bool {
        guard doc.retopoMode else { return false }
        if what.hasPrefix("start:") {
            let how: RetopoStart
            switch what.dropFirst(6) {
            case "current":
                guard (doc.project.currentVersion?.quads ?? 0) > 0 else { return false }
                how = .current
            case "autoRemesh":
                guard !doc.isBusy else { return false }
                how = .autoRemesh
            case "empty": how = .empty
            default: return false
            }
            guard doc.retopo == nil, !doc.retopoLoading else { return false }
            Task { @MainActor in
                do { try await objects.enterRetopoStarting(doc, how) }
                catch is CancellationError {}
                catch { doc.error = error.localizedDescription }
            }
            return true
        }
        if what == "done" {
            if (doc.retopo?.session.edits ?? 0) > 0 { put(self.ws, \.confirmDiscard, true) } else { doc.retopoMode = false }
            return true
        }
        if what == "discard" {
            put(self.ws, \.confirmDiscard, false)
            doc.retopoMode = false
            return true
        }
        guard let r = doc.retopo else { return false }
        switch what {
        case "merge":
            guard doc.retopoCanMerge else { return false }
            doc.retopoMerge()
        case "delete":
            guard r.selectedCount > 0 else { return false }
            doc.retopoDelete()
        case "undo":
            guard !r.session.undoStack.isEmpty else { return false }
            doc.retopoUndo()
        case "redo":
            guard !r.session.redoStack.isEmpty else { return false }
            doc.retopoRedo()
        case "xray": doc.retopoToggleXray()
        case "makeFace":
            guard (3...4).contains(r.session.drawPicks.count) else { return false }
            doc.retopoMakeFace()
        case "cancelPoints":
            guard !r.session.drawPicks.isEmpty else { return false }
            doc.retopoDrawCancel()
        case "endTube":
            guard !r.session.contourRing.isEmpty else { return false }
            doc.retopoEndContours()
        case "bridge":
            guard r.selectedCount > 0 else { return false }
            doc.retopoBridge()
        case "dissolveLoop":
            guard r.session.loop != nil else { return false }
            doc.retopoDissolveLoop()
        case "save":
            guard r.session.edits > 0, r.session.cage.faceCount > 0, !doc.isBusy else { return false }
            Task { @MainActor in
                do { _ = try await objects.saveRetopo(doc) }
                catch is CancellationError {}
                catch { doc.error = error.localizedDescription }
            }
        default:
            if what.hasPrefix("symmetry:") {
                let axis = String(what.dropFirst(9))
                if axis == "off" { doc.retopoSetSymmetry(nil); return true }
                guard let a = SymmetryAxis(rawValue: axis) else { return false }
                doc.retopoSetSymmetry(a)
                return true
            }
            if what.hasPrefix("tool:"), let tool = RetopoTool(rawValue: String(what.dropFirst(5))) {
                doc.retopoSetTool(tool)
                return true
            }
            if what.hasPrefix("select:"), let mode = CageSelectMode(rawValue: String(what.dropFirst(7))) {
                doc.retopoSetMode(mode)
                return true
            }
            if what.hasPrefix("stroke:"), let stroke = RetopoStroke(rawValue: String(what.dropFirst(7))) {
                doc.retopoSetStroke(stroke)
                return true
            }
            return false
        }
        return true
    }

    // MARK: The forms

    func closeForms() {
        for path in [\Object3DWorkspaceModel.adjustShown, \.quadsShown, \.makeShown, \.makeEmptyShown, \.retextureShown,
                     \.makeViewsShown, \.confirmClearGuides, \.confirmClearDetail, \.confirmDiscard, \.renaming] {
            put(self.ws, path, false)
        }
    }

    private func fillMake(_ doc: Object3DDocument) {
        let s = Object3DMakeSettings()
        put(self.ws, \.makeFaces, String(s.faces))
        put(self.ws, \.makeTexture, s.texture)
        put(self.ws, \.makeTextureSize, s.textureSize)
    }

    private func fillQuads(_ s: RetopoSettings) {
        put(self.ws, \.quadsTarget, String(s.targetQuads))
        put(self.ws, \.quadsSymmetry, s.symmetry.rawValue)
        put(self.ws, \.quadsSharpEdges, s.sharpEdges)
        put(self.ws, \.quadsHardSurface, s.hardSurface)
        put(self.ws, \.quadsSupportLoops, s.supportLoops)
        put(self.ws, \.quadsTriangles, s.triangles)
        put(self.ws, \.quadsNormalMap, s.normalMap)
        put(self.ws, \.quadsCharacterLoops, s.characterLoops)
        put(self.ws, \.quadsAdaptive, s.adaptive >= 0.6 ? "0.8" : s.adaptive >= 0.2 ? "0.4" : "0")
        put(self.ws, \.quadsLayout, s.layout.rawValue)
    }

    /// The Quads form's settings, nil while the target is out of range.
    func quadsSettings() -> RetopoSettings? {
        guard let target = Int(self.ws.quadsTarget.filter(\.isNumber)), RetopoSettings.quadRange.contains(target) else { return nil }
        var s = RetopoSettings()
        s.targetQuads = target
        s.symmetry = SymmetryChoice(rawValue: self.ws.quadsSymmetry) ?? .off
        s.sharpEdges = self.ws.quadsSharpEdges
        s.hardSurface = self.ws.quadsHardSurface
        s.supportLoops = self.ws.quadsHardSurface && self.ws.quadsSupportLoops
        s.triangles = self.ws.quadsTriangles
        s.normalMap = self.ws.quadsNormalMap
        s.characterLoops = self.ws.quadsCharacterLoops
        s.adaptive = Float(self.ws.quadsAdaptive) ?? 0
        s.layout = RemeshLayout(rawValue: self.ws.quadsLayout) ?? .field
        return s
    }

    /// The Adjust form's change: only what differs from the shown version.
    func adjust(_ doc: Object3DDocument) -> Object3DAdjust? {
        guard let v = doc.project.currentVersion else { return nil }
        var a = Object3DAdjust()
        a.rotate = self.ws.adjustRotate
        let axis = self.ws.adjustAxis
        if let cm = Double(self.ws.adjustSize.replacingOccurrences(of: ",", with: ".")), cm > 0,
           abs(cm - Self.currentCM(v, axis)) >= 0.1 {
            a.size = cm / 100
            a.sizeAxis = axis
        }
        a.pivot = self.ws.adjustPivot
        if let faces = Int(self.ws.adjustFaces.filter(\.isNumber)), faces > 0, faces < (v.faces ?? Int.max) { a.faces = faces }
        return a
    }

    /// The forms' fields were typed or chosen: what Adjust would make, whether Remesh can run, the loops and stamps.
    func formsChanged(_ doc: Object3DDocument) {
        if let a = self.adjust(doc) {
            put(self.ws, \.adjustSummary, a.isEmpty ? "Nothing changed yet." : a.summary)
            put(self.ws, \.adjustCanApply, !a.isEmpty)
        }
        put(self.ws, \.quadsCanRemesh, self.quadsSettings() != nil)
        if let v = doc.project.currentVersion {
            let g = doc.project.guides(of: v.number).count, d = doc.project.density(of: v.number).count
            put(self.ws, \.quadsGuides, g == 0 ? "No guide loops" : "\(g) guide loop\(g == 1 ? "" : "s")")
            put(self.ws, \.quadsStamps, "\(d) detail stamp\(d == 1 ? "" : "s")")
        }
        put(self.ws, \.viewsMethodTitle, Self.viewMethod(self.ws.viewsMethod)?.title ?? "Qwen Edit")
        put(self.ws, \.canMakeViews, self.ws.viewsFront || self.ws.viewsLeft || self.ws.viewsBack || self.ws.viewsRight)
    }

    static func viewMethod(_ raw: String) -> Object3DViewMethod? {
        switch raw {
        case "qwen": .qwen
        case "h3-image": .h3Image
        case "mv-adapter": .mvAdapter
        default: nil
        }
    }

    /// The version's size in centimetres along `axis` (one decimal), 0 without a size.
    static func currentCM(_ v: Object3DVersion, _ axis: String) -> Double {
        guard let s = v.size, s.count == 3 else { return 0 }
        let m: Double
        switch axis {
        case "width": m = s[0]
        case "depth": m = s[2]
        case "longest": m = s.max() ?? 0
        default: m = s[1]
        }
        return (m * 100 * 10).rounded() / 10
    }

    static func cmText(_ cm: Double) -> String {
        cm <= 0 ? "" : cm == cm.rounded() ? String(Int(cm)) : String(format: "%.1f", cm)
    }

    // MARK: Files dropped on the window

    /// Pictures dropped while an object is in front become its concepts (the last chosen), a .glb a new version;
    /// false when no object is in front (the window opens them as workflows).
    package func drop(_ urls: [URL]) -> Bool {
        guard let objects, let doc else { return false }
        var took = false
        for url in urls {
            if Object3DFiles.isImage(url) {
                objects.addConcept(url, to: doc)
                took = true
            } else if Object3DFiles.isGLB(url) {
                objects.importModel(url, into: doc)
                took = true
            }
        }
        return took
    }
}
