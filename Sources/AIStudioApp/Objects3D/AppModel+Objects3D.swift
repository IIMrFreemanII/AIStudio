import AIStudioLibrary
import Foundation
import GraphRuntime
import MLXDiffusionCore
import MovieCore

/// 3D objects: opening, closing and saving them, their pictures and versions, and the cloud jobs (Hunyuan3D,
/// mesh tools) behind a cost check.
extension AppModel {
    var objectStore: Object3DStore { Object3DStore(root: library.objects) }

    nonisolated static let objectAskOverKey = "object3d.askOverUSD"
    nonisolated static let objectAskOverDefault = 0.05

    /// Jobs costing more than this show the cost sheet first (0 or less: always).
    var objectAskOver: Double {
        get {
            UserDefaults.standard.object(forKey: Self.objectAskOverKey) != nil
                ? UserDefaults.standard.double(forKey: Self.objectAskOverKey) : Self.objectAskOverDefault
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.objectAskOverKey) }
    }

    func reloadObjects() { objectSummaries = objectStore.list() }

    // MARK: lifecycle

    /// A new empty object, saved at once and opened in front.
    @discardableResult
    func newObject3D() -> Object3DDocument {
        let project = Object3DProject()
        let doc = Object3DDocument(project: project, folder: objectStore.folder(project.id))
        objects.append(doc)
        activeObjectID = doc.id
        saveObject3D(doc)
        return doc
    }

    func openObject3D(_ id: UUID) {
        if objects.contains(where: { $0.id == id }) { activeObjectID = id; return }
        do {
            let project = try objectStore.load(id)
            objects.append(Object3DDocument(project: project, saved: project, folder: objectStore.folder(id)))
            activeObjectID = id
        } catch {
            reloadObjects()
            lastError = "Couldn't open the 3D object: \(error.localizedDescription)"
        }
    }

    /// ⌘W on an object: saved and closed (its job, if any, is stopped).
    func closeObject3D(_ id: UUID) {
        guard let doc = objects.first(where: { $0.id == id }) else { return }
        doc.job?.task?.cancel()
        doc.job = nil
        saveObject3D(doc)
        leaveFront(.object3d(id))
        objects.removeAll { $0.id == id }
        if activeObjectID == id { activeObjectID = nil }
    }

    /// Moves an object and everything made for it to the Trash.
    func deleteObject3D(_ id: UUID) {
        if let doc = objects.first(where: { $0.id == id }) {
            doc.job?.task?.cancel()
            leaveFront(.object3d(id))
            objects.removeAll { $0.id == id }
            if activeObjectID == id { activeObjectID = nil }
        }
        try? objectStore.delete(id, useTrash: !Self.isAutomatedRun)
        reloadObjects()
    }

    func saveObject3D(_ doc: Object3DDocument) {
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
                objects.append(Object3DDocument(project: p, saved: p, folder: objectStore.folder(id)))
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
        doc.project.name = n
        saveObject3D(doc)
    }

    // MARK: pictures

    func addReferences(_ urls: [URL], to doc: Object3DDocument) {
        for url in urls {
            do { doc.project.references.append(try objectStore.addPicture(url, to: .references, of: doc.id)) }
            catch { doc.error = "Couldn't add \(url.lastPathComponent): \(error.localizedDescription)" }
        }
        saveObject3D(doc)
    }

    /// Copies a picture into concepts/ and chooses it (a dropped photo or drawing to model).
    func addConcept(_ url: URL, to doc: Object3DDocument, source: String? = nil) {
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

    func showVersion(_ number: Int, in doc: Object3DDocument) {
        guard doc.project.version(number) != nil else { return }
        doc.project.current = number
        doc.pinMode = false
        saveObject3D(doc)
    }

    func exportGLB(_ doc: Object3DDocument, version number: Int, to url: URL) throws {
        guard let v = doc.project.version(number) else { throw CocoaError(.fileNoSuchFile) }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.copyItem(at: doc.glbURL(v), to: url)
    }

    /// A .glb from disk. With a .usdz beside it (same name) both are copied as a new version; without one the GLB goes
    /// through the mesh tools with no changes so the server writes the USDZ.
    func importModel(_ url: URL, into doc: Object3DDocument) {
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
        runObjectJob(doc, title: "Import \(url.lastPathComponent)", tasks: ["mesh-ops"], graph: { temp in
            Self.meshOpsGraph(model: url, Object3DAdjust(), temp: temp)
        }, makeVersion: { v in
            v.origin = .imported
            v.parent = nil
            v.note = note
        })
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
    func makeModel(_ doc: Object3DDocument, settings: Object3DMakeSettings) {
        doc.error = nil
        guard let pic = modelPicture(doc) else {
            doc.error = "Add a picture first: a concept or a reference to model from."
            return
        }
        let image = doc.url(pic.file)
        runObjectJob(doc, title: "Make the model", tasks: ["hunyuan3d"], graph: { temp in
            Self.hunyuanGraph(image: image, mesh: nil, settings: settings, temp: temp)
        }, makeVersion: { v in
            v.origin = .generated
            v.picture = pic.file
            v.note = "From \(pic.label)"
        })
    }

    /// Hunyuan3D's texture only, on the current version's mesh.
    func retexture(_ doc: Object3DDocument, settings: Object3DMakeSettings) {
        doc.error = nil
        guard let current = doc.project.currentVersion else { doc.error = "There is no model to retexture yet."; return }
        guard let pic = modelPicture(doc) else {
            doc.error = "Add a picture first: a concept or a reference to texture from."
            return
        }
        let image = doc.url(pic.file), mesh = doc.glbURL(current)
        runObjectJob(doc, title: "Retexture the model", tasks: ["hunyuan3d"], graph: { temp in
            Self.hunyuanGraph(image: image, mesh: mesh, settings: settings, temp: temp)
        }, makeVersion: { v in
            v.origin = .retextured
            v.picture = pic.file
            v.note = "New texture from \(pic.label)"
        })
    }

    /// Mesh tools on the current version.
    func adjust(_ doc: Object3DDocument, _ adjust: Object3DAdjust) {
        doc.error = nil
        guard let current = doc.project.currentVersion else { doc.error = "There is no model to adjust yet."; return }
        guard !adjust.isEmpty else { doc.error = "Nothing to change."; return }
        let mesh = doc.glbURL(current)
        runObjectJob(doc, title: "Adjust the model", tasks: ["mesh-ops"], graph: { temp in
            Self.meshOpsGraph(model: mesh, adjust, temp: temp)
        }, makeVersion: { v in
            v.origin = .adjusted
            v.note = adjust.summary
        })
    }

    func stopObjectJob(_ doc: Object3DDocument) {
        doc.job?.task?.cancel()
        doc.job = nil
    }

    private static func saveNode(from node: String, temp: URL) -> GraphNode {
        GraphNode(id: "save", type: "SaveModel3D", inputs: [
            "model": .link(node: node, output: "model"),
            "directory": .value(.string(temp.path)),
            "filename_prefix": .value(.string("model")),
        ])
    }

    private static func hunyuanGraph(image: URL, mesh: URL?, settings: Object3DMakeSettings, temp: URL) -> Graph {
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

    /// Checks the cost, then (after the user's OK when it's over the limit) runs `graph` as the object's job and adds the
    /// model it saves as a new version. `makeVersion` fills in what the job made it from.
    private func runObjectJob(_ doc: Object3DDocument, title: String, tasks: [String],
                              graph: @escaping (URL) -> Graph,
                              makeVersion: @escaping (inout Object3DVersion) -> Void) {
        if doc.isBusy {
            doc.error = "Wait for \(doc.job?.title.lowercased() ?? "the job") to finish."
            return
        }
        guard !connections.gpuServers.isEmpty else {
            doc.error = "Connect a GPU server first (the Servers panel)."
            return
        }
        doc.job = Object3DJob(title: "Checking the cost…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let e = await self.workflowRunEstimate(tasks: tasks, workflow: doc.project.name)
            let estimate = CostEstimate(title: title, lines: e.lines, notes: e.notes)
            // Stopped while the cost was being checked (Stop clears the job): nothing more to do.
            guard doc.job?.title == "Checking the cost…", doc.job?.task == nil else { return }
            doc.job = nil
            let start: @MainActor () -> Void = { [weak self] in
                self?.startObjectJob(doc, title: title, graph: graph, makeVersion: makeVersion)
            }
            if self.objectAskOver <= 0 || estimate.usd > self.objectAskOver {
                doc.pendingGate = CostGate(estimate: estimate, run: start)
            } else {
                start()
            }
        }
    }

    private func startObjectJob(_ doc: Object3DDocument, title: String, graph: @escaping (URL) -> Graph,
                                makeVersion: @escaping (inout Object3DVersion) -> Void) {
        guard !doc.isBusy else { doc.error = "Wait for \(doc.job?.title.lowercased() ?? "the job") to finish."; return }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aistudio-object3d", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        doc.job = Object3DJob(title: title)
        let task = Task { @MainActor [weak self] in
            defer {
                try? FileManager.default.removeItem(at: temp)
                doc.job = nil
            }
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let (outputs, jobs) = try await self.runHeadlessGraph(graph: graph(temp), title: "\(doc.project.name): \(title)") { line in
                    doc.job?.detail = line
                }
                try Task.checkCancellation()
                guard let glb = outputs.first(where: { $0.kind == .model3d && $0.url != nil })?.url else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the server returned no model"])
                }
                let usdz = glb.deletingPathExtension().appendingPathExtension("usdz")
                let n = doc.project.nextVersionNumber
                let stored = try self.objectStore.storeModel(
                    glb: glb, usdz: FileManager.default.fileExists(atPath: usdz.path) ? usdz : nil, of: doc.id, version: n)
                let info = (try? Model3D.load(glb: doc.url(stored.glb)))?.info
                let cost = self.recordGPUJobs(jobs)
                var v = Object3DVersion(number: n, glb: stored.glb, usdz: stored.usdz, parent: doc.project.current,
                                        origin: .generated, faces: info?.faces, vertices: info?.vertices,
                                        textured: info?.textured, size: info?.size, costUSD: cost)
                makeVersion(&v)
                doc.project.append(v)
                doc.project.costSpent += cost ?? 0
                self.saveObject3D(doc)
            } catch is CancellationError {
            } catch {
                doc.error = "Couldn't \(title.prefix(1).lowercased() + title.dropFirst()): \(error.localizedDescription)"
            }
        }
        doc.job?.task = task
    }

    // MARK: pins

    @discardableResult
    func addPin(position: [Double], normal: [Double], to doc: Object3DDocument) -> UUID? {
        guard let number = doc.project.currentVersion?.number else { return nil }
        let pin = Object3DPin(position: position, normal: normal)
        doc.project.setPins(doc.project.pins(of: number) + [pin], of: number)
        saveObject3D(doc)
        return pin.id
    }

    func updatePin(_ id: UUID, note: String?, resolved: Bool?, in doc: Object3DDocument) {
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
