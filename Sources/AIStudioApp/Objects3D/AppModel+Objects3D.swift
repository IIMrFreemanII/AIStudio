import AIStudioLibrary
import Foundation
import GraphRuntime
import MLXDiffusionCore
import MovieCore
import NodesRemote
import Retopo
import RetopoIO
import os

/// Why an object's job couldn't run or failed (shown in the workspace's error bar, or told to the agent).
struct Object3DError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension Object3DError {
    init(_ message: String) { self.init(message: message) }
}

/// 3D objects: opening, closing and saving them, their pictures and versions, and the cloud jobs (Hunyuan3D,
/// mesh tools) behind a cost check.
extension AppModel {
    package var objectStore: Object3DStore { Object3DStore(root: library.objects) }

    package nonisolated static let objectAskOverKey = "object3d.askOverUSD"
    nonisolated static let objectAskOverDefault = 0.05

    /// Jobs costing more than this show the cost sheet first (0 or less: always).
    var objectAskOver: Double {
        get {
            UserDefaults.standard.object(forKey: Self.objectAskOverKey) != nil
                ? UserDefaults.standard.double(forKey: Self.objectAskOverKey) : Self.objectAskOverDefault
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.objectAskOverKey) }
    }

    package func reloadObjects() { objectSummaries = objectStore.list() }

    // MARK: lifecycle

    /// A new empty object, saved at once and opened in front.
    @discardableResult
    package func newObject3D() -> Object3DDocument {
        let project = Object3DProject()
        let doc = Object3DDocument(project: project, folder: objectStore.folder(project.id))
        objects.append(doc)
        objectChat(doc)
        activeObjectID = doc.id
        saveObject3D(doc)
        return doc
    }

    /// A new object opened in front, filled in one go (the Studio agent's object_create, the viewer's Make 3D and Open
    /// as 3D Object): a name, a brief, reference pictures, a picture to model from (copied into concepts and chosen) and
    /// a GLB to import (a job when it has no USDZ beside it), each optional. Problems land on `doc.error`, as the
    /// buttons' do.
    @discardableResult
    package func newObject3D(name: String?, brief: String? = nil, references: [URL] = [], concept: URL? = nil,
                     conceptSource: String? = nil, model: URL? = nil) -> Object3DDocument {
        let doc = newObject3D()
        if let name { renameObject3D(doc, to: name) }
        if let brief = brief?.trimmingCharacters(in: .whitespacesAndNewlines), !brief.isEmpty { doc.project.brief = brief }
        if !references.isEmpty { addReferences(references, to: doc) }
        if let concept { addConcept(concept, to: doc, source: conceptSource) }
        saveObject3D(doc)
        if let model { importModel(model, into: doc) }
        return doc
    }

    /// The viewer's Make 3D: a new 3D object named after the picture with it as the chosen concept, opened in front, and
    /// Make 3D started with the default settings (the cost sheet asks when it's over the Ask-over line).
    @discardableResult
    package func makeObject3D(fromPicture url: URL, title: String?) -> Object3DDocument {
        let doc = newObject3D(name: Self.objectName(title, url), concept: url, conceptSource: "From \(title ?? url.lastPathComponent)")
        if doc.error == nil, doc.project.concept != nil { makeModel(doc, settings: Object3DMakeSettings()) }
        return doc
    }

    /// The viewer's Open as 3D Object: a new 3D object with the GLB imported as v1, opened in front.
    @discardableResult
    package func openModelAsObject3D(_ url: URL, title: String?) -> Object3DDocument {
        newObject3D(name: Self.objectName(title, url), model: url)
    }

    /// A new object's name from the viewer: its title (trimmed, at most 60 characters) or else the file's name without extension.
    nonisolated static func objectName(_ title: String?, _ url: URL) -> String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? url.deletingPathExtension().lastPathComponent : String(t.prefix(60))
    }

    package func openObject3D(_ id: UUID) {
        if objects.contains(where: { $0.id == id }) { activeObjectID = id; return }
        do {
            let project = try objectStore.load(id)
            let doc = Object3DDocument(project: project, saved: project, folder: objectStore.folder(id))
            objects.append(doc)
            objectChat(doc)
            activeObjectID = id
        } catch {
            reloadObjects()
            lastError = "Couldn't open the 3D object: \(error.localizedDescription)"
        }
    }

    /// ⌘W on an object: saved and closed (its job, if any, is stopped).
    package func closeObject3D(_ id: UUID) {
        guard let doc = objects.first(where: { $0.id == id }) else { return }
        doc.job?.cancel?()
        doc.job = nil
        closeObjectChat(doc)
        saveObject3D(doc)
        leaveFront(.object3d(id))
        objects.removeAll { $0.id == id }
        if activeObjectID == id { activeObjectID = nil }
    }

    /// Moves an object and everything made for it to the Trash.
    package func deleteObject3D(_ id: UUID) {
        var chatID = (try? objectStore.load(id))?.chatID
        if let doc = objects.first(where: { $0.id == id }) {
            chatID = doc.project.chatID ?? chatID
            doc.job?.cancel?()
            if let chat = doc.chat {
                stopReply(chat)
                helperChats.removeAll { $0 === chat }
                doc.chat = nil
            }
            leaveFront(.object3d(id))
            objects.removeAll { $0.id == id }
            if activeObjectID == id { activeObjectID = nil }
        }
        if let chatID {
            chatStore.delete(chatID, useTrash: !Self.isAutomatedRun)
            reloadChats()
        }
        try? objectStore.delete(id, useTrash: !Self.isAutomatedRun)
        reloadObjects()
    }

    package func saveObject3D(_ doc: Object3DDocument) {
        guard doc.isDirty else { return }
        do {
            doc.project.modified = Date()
            try objectStore.save(doc.project)
            doc.saved = doc.project
            let p = doc.project
            func existing(_ relative: String?) -> URL? {
                guard let relative else { return nil }
                let u = doc.url(relative)
                return FileManager.default.fileExists(atPath: u.path) ? u : nil
            }
            let row = Object3DSummary(id: p.id, name: p.name, versions: p.versions.count, modified: p.modified,
                                      model: existing(p.currentVersion?.usdz),
                                      picture: existing((p.concept ?? p.references.first)?.file))
            if let i = objectSummaries.firstIndex(where: { $0.id == p.id }) {
                objectSummaries[i] = row
                objectSummaries.sort { $0.modified > $1.modified }
            } else {
                reloadObjects()
            }
        } catch {
            doc.error = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// The session timer: changed objects are written, and which are open (and in front) is kept for the next launch.
    func saveObjects3D() {
        for doc in objects { saveObject3D(doc) }
        guard persistSettings, !Self.isAutomatedRun else { return }
        UserDefaults.standard.set(objects.map(\.id.uuidString), forKey: "openObjects3D")
        UserDefaults.standard.set(activeObjectID?.uuidString, forKey: "activeObject3D")
    }

    func restoreOpenObjects() {
        reloadObjects()
        guard persistSettings, !Self.isAutomatedRun else { return }
        for s in UserDefaults.standard.stringArray(forKey: "openObjects3D") ?? [] {
            if let id = UUID(uuidString: s), let p = try? objectStore.load(id) {
                let doc = Object3DDocument(project: p, saved: p, folder: objectStore.folder(id))
                objects.append(doc)
                objectChat(doc)
            }
        }
        if let s = UserDefaults.standard.string(forKey: "activeObject3D"), let id = UUID(uuidString: s),
           objects.contains(where: { $0.id == id }), activeChatID == nil, activeMovieID == nil {
            activeObjectID = id
        }
    }

    func renameObject3D(_ doc: Object3DDocument, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != doc.project.name else { return }
        // The agent chat's title follows the name ("<name> · Agent") unless it was changed by hand.
        if let chat = doc.chat, chat.transcript.title == "\(doc.project.name) · Agent" { chat.transcript.title = "\(n) · Agent" }
        doc.project.name = n
        saveObject3D(doc)
    }

    // MARK: pictures

    package func addReferences(_ urls: [URL], to doc: Object3DDocument) {
        for url in urls {
            do { doc.project.references.append(try objectStore.addPicture(url, to: .references, of: doc.id)) }
            catch { doc.error = "Couldn't add \(url.lastPathComponent): \(error.localizedDescription)" }
        }
        saveObject3D(doc)
    }

    /// Copies a picture into concepts/ and chooses it (a dropped photo or drawing to model).
    package func addConcept(_ url: URL, to doc: Object3DDocument, source: String? = nil) {
        do {
            let picture = try objectStore.addPicture(url, to: .concepts, of: doc.id, note: source)
            doc.project.concepts.append(picture)
            doc.project.chosenConcept = picture.id
            saveObject3D(doc)
        } catch {
            doc.error = "Couldn't add \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func useAsConcept(_ reference: Object3DPicture, in doc: Object3DDocument) {
        do {
            let picture = try objectStore.addPicture(doc.url(reference.file), to: .concepts, of: doc.id,
                                                     note: reference.source)
            doc.project.concepts.append(picture)
            doc.project.chosenConcept = picture.id
            saveObject3D(doc)
        } catch {
            doc.error = "Couldn't use the picture: \(error.localizedDescription)"
        }
    }

    func chooseConcept(_ id: UUID, in doc: Object3DDocument) {
        guard doc.project.concepts.contains(where: { $0.id == id }) else { return }
        doc.project.chosenConcept = id
        saveObject3D(doc)
    }

    func removePicture(_ id: UUID, from doc: Object3DDocument) {
        if let removed = doc.project.removePicture(id) { objectStore.removeFile(removed.file, of: doc.id) }
        saveObject3D(doc)
    }

    // MARK: versions

    package func showVersion(_ number: Int, in doc: Object3DDocument) {
        guard doc.project.version(number) != nil else { return }
        doc.project.current = number
        doc.pinMode = false
        doc.guideMode = false
        doc.detailMode = false
        saveObject3D(doc)
    }

    func exportGLB(_ doc: Object3DDocument, version number: Int, to url: URL) throws {
        guard let v = doc.project.version(number) else { throw CocoaError(.fileNoSuchFile) }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.copyItem(at: doc.glbURL(v), to: url)
    }

    /// A .glb from disk. With a .usdz beside it (same name) both are copied as a new version; without one the GLB goes
    /// through the mesh tools with no changes so the server writes the USDZ.
    package func importModel(_ url: URL, into doc: Object3DDocument) {
        doc.error = nil
        guard !doc.isBusy else { doc.error = "Wait for \(doc.job?.title ?? "the job") to finish."; return }
        let usdz = url.deletingPathExtension().appendingPathExtension("usdz")
        let note = "Imported \(url.lastPathComponent)"
        if FileManager.default.fileExists(atPath: usdz.path) {
            do {
                let n = doc.project.nextVersionNumber
                let stored = try objectStore.storeModel(glb: url, usdz: usdz, of: doc.id, version: n)
                let info = try Model3D.load(glb: doc.url(stored.glb)).info
                doc.project.append(Object3DVersion(number: n, glb: stored.glb, usdz: stored.usdz, parent: nil,
                                                   origin: .imported, note: note, faces: info.faces,
                                                   vertices: info.vertices, textured: info.textured, size: info.size))
                saveObject3D(doc)
            } catch {
                doc.error = "Couldn't import \(url.lastPathComponent): \(error.localizedDescription)"
            }
            return
        }
        launchObjectJob(doc, ObjectJobPlan(title: "Import \(url.lastPathComponent)", tasks: ["mesh-ops"], graph: { temp in
            Self.meshOpsGraph(model: url, Object3DAdjust(), temp: temp)
        }, makeVersion: { v in
            v.origin = .imported
            v.parent = nil
            v.note = note
        }))
    }

    // MARK: cloud jobs

    /// The picture to model from: the chosen concept, else the first reference.
    private func modelPicture(_ doc: Object3DDocument) -> (file: String, label: String)? {
        if let c = doc.project.concept, let i = doc.project.concepts.firstIndex(where: { $0.id == c.id }) {
            return (c.file, "concept \(i + 1)")
        }
        if let r = doc.project.references.first { return (r.file, "reference 1") }
        return nil
    }

    /// Hunyuan3D from the chosen concept (else the first reference).
    package func makeModel(_ doc: Object3DDocument, settings: Object3DMakeSettings) {
        launchObjectJob(doc) { try self.makeModelPlan(doc, settings) }
    }

    /// Hunyuan3D's texture only, on the current version's mesh.
    func retexture(_ doc: Object3DDocument, settings: Object3DMakeSettings) {
        launchObjectJob(doc) { try self.retexturePlan(doc, settings) }
    }

    /// Mesh tools on the current version.
    package func adjust(_ doc: Object3DDocument, _ adjust: Object3DAdjust) {
        launchObjectJob(doc) { try self.adjustPlan(doc, adjust) }
    }

    package func makeModelNow(_ doc: Object3DDocument, settings: Object3DMakeSettings) async throws -> Object3DVersion? {
        try await runVersionJob(doc, try makeModelPlan(doc, settings))
    }

    func retextureNow(_ doc: Object3DDocument, settings: Object3DMakeSettings) async throws -> Object3DVersion? {
        try await runVersionJob(doc, try retexturePlan(doc, settings))
    }

    func adjustNow(_ doc: Object3DDocument, _ adjust: Object3DAdjust) async throws -> Object3DVersion? {
        try await runVersionJob(doc, try adjustPlan(doc, adjust))
    }

    /// The Remesh button: our own retopology on this Mac as a new version; errors go to the workspace's error bar.
    func remesh(_ doc: Object3DDocument, _ settings: RetopoSettings) {
        doc.error = nil
        Task { @MainActor [weak self] in
            do { _ = try await self?.remeshNow(doc, settings) }
            catch is CancellationError {}
            catch { doc.error = error.localizedDescription }
        }
    }

    /// Runs the local retopology job on the shown version and adds the result as a new version. No GPU server and no
    /// cost sheet: it runs on this Mac for free.
    package func remeshNow(_ doc: Object3DDocument, _ settings: RetopoSettings) async throws -> Object3DVersion {
        guard let current = doc.project.currentVersion else { throw Object3DError("There is no model to remesh yet.") }
        if doc.isBusy { throw Object3DError("Wait for \(doc.job?.title.lowercased() ?? "the job") to finish.") }
        let flag = CancelFlag()
        let job = Object3DJob(title: "Remeshing on this Mac")
        doc.job = job
        doc.job?.cancel = { flag.cancel() }
        defer { if doc.job?.id == job.id { doc.job = nil } }
        let source = doc.glbURL(current)
        var settings = settings
        settings.guides = current.guides ?? GuideCurves()
        settings.density = current.density ?? DensityPaint()
        let jobSettings = settings
        let work = Task.detached(priority: .userInitiated) { () throws -> RetopoResult in
            try RetopoJob.run(source: source, settings: jobSettings, progress: { stage in
                Task { @MainActor in if doc.job?.id == job.id { doc.job?.detail = stage.label } }
            }, isCancelled: { flag.isCancelled })
        }
        let result: RetopoResult
        do {
            result = try await withTaskCancellationHandler { try await work.value } onCancel: { flag.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as RetopoIO.RetopoError {
            throw Object3DError(e.message)
        } catch {
            throw Object3DError("Couldn't remesh the model: \(error.localizedDescription)")
        }
        try Task.checkCancellation()

        var used = settings
        used.guides = result.guides
        used.layout = result.remesh.layout
        var note = used.summary(used: result.symmetry)
        if settings.layout == .patches && result.remesh.layout != .patches {
            note += " · patch layout not possible (\(result.remesh.patches?.failure ?? "unknown")), field layout used"
        }
        return try storeRetopoResult(doc, result, parent: doc.project.current, note: note,
                                     guides: result.guides.isEmpty ? nil : result.guides, density: current.density)
    }

    /// Writes a retopology result's GLB into the object's folder and appends it as a new, current version (origin
    /// .adjusted). `density` is the version's detail stamps (same space, so they show again on the result).
    func storeRetopoResult(_ doc: Object3DDocument, _ result: RetopoResult, parent: Int?, note: String,
                           guides: GuideCurves?, density: DensityPaint?) throws -> Object3DVersion {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aistudio-object3d", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let glb = temp.appendingPathComponent("model.glb")
        try result.glb.write(to: glb, options: .atomic)
        let n = doc.project.nextVersionNumber
        let stored = try objectStore.storeModel(glb: glb, usdz: nil, of: doc.id, version: n)
        let info = (try? Model3D.load(glb: doc.url(stored.glb)))?.info
        var v = Object3DVersion(number: n, glb: stored.glb, usdz: stored.usdz, parent: parent,
                                origin: .adjusted, note: note,
                                faces: info?.faces, vertices: info?.vertices, quads: info?.quads,
                                textured: info?.textured, size: info?.size, costUSD: nil)
        v.guides = guides
        v.density = density
        doc.project.append(v)
        saveObject3D(doc)
        return v
    }

    func stopObjectJob(_ doc: Object3DDocument) {
        doc.job?.cancel?()
        doc.job = nil
    }

    // MARK: job plans

    /// What a model job runs: its graph (given a temporary folder to save into) and how the new version is described.
    fileprivate struct ObjectJobPlan {
        var title: String
        var tasks: [String]
        var graph: (URL) -> Graph
        var makeVersion: (inout Object3DVersion) -> Void
    }

    private func makeModelPlan(_ doc: Object3DDocument, _ settings: Object3DMakeSettings) throws -> ObjectJobPlan {
        guard let pic = modelPicture(doc) else {
            throw Object3DError("Add a picture first: a concept or a reference to model from.")
        }
        let (image, sides, suffix) = viewInputs(doc, pic.file)
        return ObjectJobPlan(title: "Make the model", tasks: ["hunyuan3d"], graph: { temp in
            Self.hunyuanGraph(image: image, mesh: nil, settings: settings, temp: temp, sides: sides)
        }, makeVersion: { v in
            v.origin = .generated
            v.picture = pic.file
            v.note = "From \(pic.label)\(suffix)"
        })
    }

    private func retexturePlan(_ doc: Object3DDocument, _ settings: Object3DMakeSettings) throws -> ObjectJobPlan {
        guard let current = doc.project.currentVersion else { throw Object3DError("There is no model to retexture yet.") }
        guard let pic = modelPicture(doc) else {
            throw Object3DError("Add a picture first: a concept or a reference to texture from.")
        }
        let (image, sides, suffix) = viewInputs(doc, pic.file)
        let mesh = doc.glbURL(current)
        return ObjectJobPlan(title: "Retexture the model", tasks: ["hunyuan3d"], graph: { temp in
            Self.hunyuanGraph(image: image, mesh: mesh, settings: settings, temp: temp, sides: sides)
        }, makeVersion: { v in
            v.origin = .retextured
            v.picture = pic.file
            v.note = "New texture from \(pic.label)\(suffix)"
        })
    }

    /// The front picture, the side views to send and the note's suffix: with the multi-view switch on (and side views
    /// present) the front view replaces the model picture; otherwise the model picture and no views.
    private func viewInputs(_ doc: Object3DDocument, _ pictureFile: String) -> (URL, [(Object3DViewSide, URL)], String) {
        guard doc.project.usesViews else { return (doc.url(pictureFile), [], "") }
        let sides = doc.project.sideViews.map { ($0.side, doc.url($0.file)) }
        return (doc.url(doc.project.view(.front)?.file ?? pictureFile), sides, " with \(sides.count) views")
    }

    private func adjustPlan(_ doc: Object3DDocument, _ adjust: Object3DAdjust) throws -> ObjectJobPlan {
        guard let current = doc.project.currentVersion else { throw Object3DError("There is no model to adjust yet.") }
        guard !adjust.isEmpty else { throw Object3DError("Nothing to change.") }
        let mesh = doc.glbURL(current)
        return ObjectJobPlan(title: "Adjust the model", tasks: ["mesh-ops"], graph: { temp in
            Self.meshOpsGraph(model: mesh, adjust, temp: temp)
        }, makeVersion: { v in
            v.origin = .adjusted
            v.note = adjust.summary
        })
    }

    private static func saveNode(from node: String, temp: URL) -> GraphNode {
        GraphNode(id: "save", type: "SaveModel3D", inputs: [
            "model": .link(node: node, output: "model"),
            "directory": .value(.string(temp.path)),
            "filename_prefix": .value(.string("model")),
        ])
    }

    private static func hunyuanGraph(image: URL, mesh: URL?, settings: Object3DMakeSettings, temp: URL,
                                sides: [(Object3DViewSide, URL)] = []) -> Graph {
        var nodes = [GraphNode(id: "image", type: "LoadImage", inputs: ["path": .value(.string(image.path))])]
        var inputs: [String: NodeInput] = [
            "image": .link(node: "image", output: "image"),
            "faces": .value(.int(settings.faces)),
            "texture": .value(.bool(settings.texture)),
            "texture_size": .value(.string(settings.textureSize)),
            "seed": .value(.int(settings.seed)),
        ]
        if let mesh {
            nodes.append(GraphNode(id: "mesh", type: "LoadModel3D", inputs: ["path": .value(.string(mesh.path))]))
            inputs["mesh"] = .link(node: "mesh", output: "model")
        }
        for (side, url) in sides where side != .front {
            nodes.append(GraphNode(id: "view-\(side.rawValue)", type: "LoadImage", inputs: ["path": .value(.string(url.path))]))
            inputs[side.rawValue] = .link(node: "view-\(side.rawValue)", output: "image")
        }
        nodes.append(GraphNode(id: "hunyuan", type: "RemoteHunyuan3D", inputs: inputs))
        nodes.append(saveNode(from: "hunyuan", temp: temp))
        return Graph(nodes: nodes)
    }

    private static func meshOpsGraph(model: URL, _ a: Object3DAdjust, temp: URL) -> Graph {
        let r = a.rotate + [0, 0, 0]
        return Graph(nodes: [
            GraphNode(id: "model", type: "LoadModel3D", inputs: ["path": .value(.string(model.path))]),
            GraphNode(id: "ops", type: "RemoteMeshOps", inputs: [
                "model": .link(node: "model", output: "model"),
                "rotate_x": .value(.double(r[0])), "rotate_y": .value(.double(r[1])), "rotate_z": .value(.double(r[2])),
                "size": .value(.double(a.size)), "size_axis": .value(.string(a.sizeAxis)),
                "pivot": .value(.string(a.pivot)), "faces": .value(.int(a.faces)),
            ]),
            saveNode(from: "ops", temp: temp),
        ])
    }

    // MARK: running jobs

    /// Shows the cost sheet when `estimate` is over the Ask-over line (or the line is 0) and waits for Run (true) or
    /// Cancel / dismiss (false). Under the line: true at once. A cancelled task clears the sheet.
    func approveObjectJob(_ doc: Object3DDocument, _ estimate: CostEstimate) async throws -> Bool {
        guard objectAskOver <= 0 || estimate.usd > objectAskOver else { return true }
        final class Pressed { var run = false }
        let pressed = Pressed()
        let gate = CostGate(estimate: estimate, run: { pressed.run = true })
        doc.pendingGate = gate
        defer { if doc.pendingGate?.id == gate.id { doc.pendingGate = nil } }
        while doc.pendingGate?.id == gate.id { try await Task.sleep(for: .milliseconds(200)) }
        return pressed.run
    }

    /// When the object's agent chat has its language model running: it stays up (and billed) while the job runs,
    /// since the agent waits for the result. The real run on 2026-12-01 spent more on that H100 than on the 3D work.
    func objectLLMNotes(_ doc: Object3DDocument) -> [String] {
        guard let key = doc.chat?.modelKey, let s = llm.status(key), s.isActive else { return [] }
        let name = llm.model(key)?.name ?? key.modelID
        var note = "The agent's language model (\(name)\(s.gpu.map { ", \($0)" } ?? "")) stays up while this runs"
        if let p = s.usdPerSecond, p > 0 { note += ", about \(CostEstimate.format(p * 60)) a minute, not counted above" }
        if let c = s.costUSD, c > 0 { note += "; it has used \(CostEstimate.format(c)) so far" }
        return [note + "."]
    }

    private func preflightObjectJob(_ doc: Object3DDocument) throws {
        if doc.isBusy { throw Object3DError("Wait for \(doc.job?.title.lowercased() ?? "the job") to finish.") }
        guard !connections.gpuServers.isEmpty else { throw Object3DError("Connect a GPU server first (the Servers panel).") }
    }

    /// The buttons' side of a job: the plan is checked now (a problem shows at once), then the job runs in a task
    /// whose failure goes to the workspace's error bar.
    fileprivate func launchObjectJob(_ doc: Object3DDocument, _ plan: () throws -> ObjectJobPlan) {
        doc.error = nil
        do { launchObjectJob(doc, try plan()) } catch { doc.error = error.localizedDescription }
    }

    fileprivate func launchObjectJob(_ doc: Object3DDocument, _ plan: ObjectJobPlan) {
        do { try preflightObjectJob(doc) } catch { doc.error = error.localizedDescription; return }
        Task { @MainActor [weak self] in
            do { _ = try await self?.runVersionJob(doc, plan) }
            catch is CancellationError {}
            catch { doc.error = error.localizedDescription }
        }
    }

    /// Cost check, the user's OK when it's over the limit, then the job with its status line; `body` does the work in a
    /// temporary folder and may report progress. Returns nil when the cost sheet was declined. Failures other than
    /// Object3DError become "Couldn't <job>: …"; a stop (Stop button or a cancelled caller) throws CancellationError.
    func runObjectWork<T: Sendable>(
        _ doc: Object3DDocument, title: String, jobTitle: String? = nil, tasks: [String],
        body: @escaping @MainActor (_ temp: URL, _ detail: @escaping @MainActor (String) -> Void) async throws -> T
    ) async throws -> T? {
        try preflightObjectJob(doc)
        let job = Object3DJob(title: "Checking the cost…")
        doc.job = job
        let shown = jobTitle ?? title
        let work = Task<T?, Error> { @MainActor [self] in
            let e = await workflowRunEstimate(tasks: tasks, workflow: doc.project.name)
            try Task.checkCancellation()
            let estimate = CostEstimate(title: title, lines: e.lines, notes: e.notes + objectLLMNotes(doc))
            guard try await approveObjectJob(doc, estimate) else { return nil }
            // Stopped while the sheet was up (Stop clears the job).
            guard doc.job?.id == job.id else { throw CancellationError() }
            doc.job?.title = shown
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("aistudio-object3d", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let result = try await body(temp) { line in
                    if doc.job?.id == job.id { doc.job?.detail = line }
                }
                try Task.checkCancellation()
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as Object3DError {
                throw e
            } catch {
                throw Object3DError("Couldn't \(shown.prefix(1).lowercased() + shown.dropFirst()): \(error.localizedDescription)")
            }
        }
        doc.job?.cancel = { work.cancel() }
        defer { if doc.job?.id == job.id { doc.job = nil } }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Runs a model job and adds the model it saves as a new version (nil: the cost sheet was declined).
    private func runVersionJob(_ doc: Object3DDocument, _ plan: ObjectJobPlan) async throws -> Object3DVersion? {
        try await runObjectWork(doc, title: plan.title, tasks: plan.tasks) { [self] temp, detail in
            let (outputs, jobs) = try await runHeadlessGraph(graph: plan.graph(temp), title: "\(doc.project.name): \(plan.title)",
                                                             progress: detail)
            try Task.checkCancellation()
            guard let glb = outputs.first(where: { $0.kind == .model3d && $0.url != nil })?.url else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the server returned no model"])
            }
            let usdz = glb.deletingPathExtension().appendingPathExtension("usdz")
            let n = doc.project.nextVersionNumber
            let stored = try objectStore.storeModel(
                glb: glb, usdz: FileManager.default.fileExists(atPath: usdz.path) ? usdz : nil, of: doc.id, version: n)
            let info = (try? Model3D.load(glb: doc.url(stored.glb)))?.info
            let cost = recordGPUJobs(jobs)
            var v = Object3DVersion(number: n, glb: stored.glb, usdz: stored.usdz, parent: doc.project.current,
                                    origin: .generated, faces: info?.faces, vertices: info?.vertices, quads: info?.quads,
                                    textured: info?.textured, size: info?.size, costUSD: cost)
            v.pictureViews = info?.pictureViews
            plan.makeVersion(&v)
            doc.project.append(v)
            doc.project.costSpent += cost ?? 0
            saveObject3D(doc)
            return v
        }
    }

    // MARK: concept pictures

    /// Draws `count` (1…4) concept pictures with MiniMax H3 Image from `prompt`, passing up to four pictures as
    /// <Picture 1>…: `base` (a concept to change) first, then the given references, in order. New concepts are added
    /// to the concepts (source = the prompt); with a base, the first new one is chosen. Nil when declined.
    func drawConcepts(_ doc: Object3DDocument, prompt: String, count: Int, references: [UUID],
                      base: UUID?) async throws -> [Object3DPicture]? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Object3DError("Say what to draw.") }
        let count = min(max(count, 1), 4)
        func picture(_ id: UUID) -> Object3DPicture? {
            doc.project.references.first { $0.id == id } ?? doc.project.concepts.first { $0.id == id }
        }
        var inputs: [Object3DPicture] = []
        var baseNumber: Int?
        if let base {
            guard let i = doc.project.concepts.firstIndex(where: { $0.id == base }) else {
                throw Object3DError("There is no such concept to change.")
            }
            inputs.append(doc.project.concepts[i])
            baseNumber = i + 1
        }
        for id in references {
            guard let p = picture(id) else { throw Object3DError("There is no such picture: \(id.uuidString).") }
            inputs.append(p)
        }
        let files = inputs.prefix(RemoteH3ImageNode.pictures.count).map { doc.url($0.file) }
        let title = baseNumber.map { "Change concept \($0)" } ?? "Draw \(count) concept\(count == 1 ? "" : "s")"
        let withBase = base != nil
        let serverText = doc.project.multiView
            ? text + " Show it seen straight from the front, the whole object centred, plain light background." : text
        return try await runObjectWork(doc, title: title, jobTitle: "Drawing concepts",
                                       tasks: Array(repeating: "h3-image", count: count)) { [self] temp, detail in
            var made: [Object3DPicture] = []
            for n in 1...count {
                try Task.checkCancellation()
                var nodes: [GraphNode] = []
                var inputsOf: [String: NodeInput] = [
                    "prompt": .value(.string(serverText)),
                    "seed": .value(.int(Int.random(in: 0...Int(UInt32.max)))),
                    "width": .value(.int(1024)), "height": .value(.int(1024)),
                ]
                for (i, file) in files.enumerated() {
                    nodes.append(GraphNode(id: "load\(i + 1)", type: "LoadImage", inputs: ["path": .value(.string(file.path))]))
                    inputsOf[RemoteH3ImageNode.pictures[i]] = .link(node: "load\(i + 1)", output: "image")
                }
                nodes.append(GraphNode(id: "draw", type: "RemoteH3Image", inputs: inputsOf))
                nodes.append(GraphNode(id: "save", type: "SaveImage", inputs: [
                    "image": .link(node: "draw", output: "image"),
                    "directory": .value(.string(temp.path)),
                    "filename_prefix": .value(.string("concept")),
                ]))
                let (outputs, jobs) = try await runHeadlessGraph(graph: Graph(nodes: nodes),
                                                                 title: "\(doc.project.name): \(title)") { line in
                    detail("Concept \(n) of \(count) · \(line)")
                }
                try Task.checkCancellation()
                guard let url = outputs.first(where: { $0.kind == .image && $0.url != nil })?.url else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the server returned no picture"])
                }
                let picture = try objectStore.addPicture(url, to: .concepts, of: doc.id, note: text)
                doc.project.concepts.append(picture)
                if withBase && made.isEmpty { doc.project.chosenConcept = picture.id }
                doc.project.costSpent += recordGPUJobs(jobs) ?? 0
                saveObject3D(doc)
                made.append(picture)
            }
            return made
        }
    }

    // MARK: guide loops

    /// Adds a drawn guide curve (label "") to the shown version; ignored with too few points.
    package func addGuide(_ points: [SIMD3<Float>], closed: Bool, to doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        var guides = doc.project.guides(of: number)
        guides.append(points, closed: closed)
        doc.project.setGuides(guides, of: number)
        saveObject3D(doc)
    }

    package func removeGuide(at index: Int, from doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        var guides = doc.project.guides(of: number)
        guard index >= 0, index < guides.count else { return }
        guides.remove(index)
        doc.project.setGuides(guides, of: number)
        saveObject3D(doc)
    }

    package func clearGuides(_ doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        doc.project.setGuides(GuideCurves(), of: number)
        saveObject3D(doc)
    }

    // MARK: detail stamps

    /// Adds a detail stamp (more quads for factor > 1, fewer for < 1) to the shown version.
    package func addDetail(at point: SIMD3<Float>, radius: Float, factor: Float, to doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        var density = doc.project.density(of: number)
        density.append(point, radius: radius, factor: factor)
        doc.project.setDensity(density, of: number)
        saveObject3D(doc)
    }

    /// Removes the last stamp of the shown version.
    package func undoDetail(_ doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        var density = doc.project.density(of: number)
        density.removeLast()
        doc.project.setDensity(density, of: number)
        saveObject3D(doc)
    }

    package func clearDetail(_ doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        doc.project.setDensity(DensityPaint(), of: number)
        saveObject3D(doc)
    }

    /// Finds face and body loops on the shown version (on this Mac, free) and replaces its found guides with them;
    /// drawn guides stay. Returns what was found.
    package func findLoops(_ doc: Object3DDocument) async throws -> FoundLoops {
        guard let current = doc.project.currentVersion else { throw Object3DError("There is no model yet.") }
        let number = current.number
        let source = doc.glbURL(current)
        doc.findingLoops = true
        defer { doc.findingLoops = false }
        let found: FoundLoops
        do {
            found = try await Task.detached(priority: .userInitiated) {
                try CharacterLoops.find(model: source, options: LoopOptions())
            }.value
        } catch {
            throw Object3DError("Couldn't find loops: \(error.localizedDescription)")
        }
        var guides = doc.project.guides(of: number)
        guides.filter { $0.isEmpty }
        guides.append(contentsOf: found.guides)
        doc.project.setGuides(guides, of: number)
        saveObject3D(doc)
        return found
    }

    // MARK: pins

    @discardableResult
    package func addPin(position: [Double], normal: [Double], to doc: Object3DDocument) -> UUID? {
        guard let number = doc.project.currentVersion?.number else { return nil }
        let pin = Object3DPin(position: position, normal: normal)
        doc.project.setPins(doc.project.pins(of: number) + [pin], of: number)
        saveObject3D(doc)
        return pin.id
    }

    package func updatePin(_ id: UUID, note: String?, resolved: Bool?, in doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        var pins = doc.project.pins(of: number)
        guard let i = pins.firstIndex(where: { $0.id == id }) else { return }
        if let note { pins[i].note = note }
        if let resolved { pins[i].resolved = resolved }
        doc.project.setPins(pins, of: number)
        saveObject3D(doc)
    }

    func removePin(_ id: UUID, from doc: Object3DDocument) {
        guard let number = doc.project.currentVersion?.number else { return }
        doc.project.setPins(doc.project.pins(of: number).filter { $0.id != id }, of: number)
        saveObject3D(doc)
    }
}

/// The remesh job's stop switch, read from the background thread and set by the Stop button.
final class CancelFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func cancel() { lock.withLock { $0 = true } }
    var isCancelled: Bool { lock.withLock { $0 } }
}

extension FoundLoops {
    /// The kinds of loops found ("eyes", "mouth", "folds", "neck", ...), in a fixed order.
    var kinds: [String] {
        let groups: [(String, String)] = [("eye", "eyes"), ("mouth", "mouth"), ("fold", "folds"), ("neck", "neck"),
                                          ("shoulder", "shoulders"), ("elbow", "elbows"), ("knee", "knees")]
        return groups.filter { g in guides.labels.contains { $0.hasPrefix(g.0) } }.map(\.1)
    }

    /// "Found 9 loops: eyes, mouth, folds, neck" or "No face or body found".
    var summary: String {
        guard guides.count > 0 else { return "No face or body found" }
        let kinds = self.kinds
        return "Found \(guides.count) loop\(guides.count == 1 ? "" : "s")" + (kinds.isEmpty ? "" : ": " + kinds.joined(separator: ", "))
    }
}
