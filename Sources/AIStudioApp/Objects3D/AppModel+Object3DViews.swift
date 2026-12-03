import AIStudioLibrary
import Foundation
import GraphRuntime
import ImageIO
import MovieCore
import NodesRemote
import UniformTypeIdentifiers

/// The prompts and angles used to draw an object's side views.
enum Object3DViewPrompts {
    /// Qwen's multi-angle LoRA names the side the camera is on: its "right side view" shows the profile facing left,
    /// which is Hunyuan3D-2mv's "left" (and the other way round).
    static func qwen(_ side: Object3DViewSide) -> String {
        switch side {
        case .front: "<sks> front view eye-level shot medium shot"
        case .left: "<sks> right side view eye-level shot medium shot"
        case .back: "<sks> back view eye-level shot medium shot"
        case .right: "<sks> left side view eye-level shot medium shot"
        }
    }

    static func h3Image(_ side: Object3DViewSide) -> String {
        let place: String
        switch side {
        case .front: place = "straight from the front"
        case .left: place = "from its side, in profile facing left"
        case .back: place = "from behind"
        case .right: place = "from its side, in profile facing right"
        }
        return "The same object as in <Picture 1>, seen \(place), with the same design, colours and proportions. "
            + "The whole object centred on a plain light grey background, even studio light."
    }

    static func azimuth(_ side: Object3DViewSide) -> Int {
        switch side {
        case .front: 0
        case .left: 90
        case .back: 180
        case .right: 270
        }
    }
}

/// Multi-view pictures of a 3D object: making them in the cloud, choosing your own, and the Multi-view switch.
extension AppModel {
    /// The picture views are made from: the chosen concept, else the first reference.
    func viewSource(_ doc: Object3DDocument) -> Object3DPicture? {
        doc.project.concept ?? doc.project.references.first
    }

    /// The button's side: the job runs in a task whose failure goes to the workspace's error bar.
    func makeViews(_ doc: Object3DDocument, method: Object3DViewMethod, sides: [Object3DViewSide]) {
        doc.error = nil
        Task { @MainActor in
            do { _ = try await makeViewsNow(doc, method: method, sides: sides) }
            catch is CancellationError {}
            catch { doc.error = error.localizedDescription }
        }
    }

    /// Makes the given views from the source picture and stores them (replacing any on those sides). Nil when the cost
    /// sheet was declined.
    package func makeViewsNow(_ doc: Object3DDocument, method: Object3DViewMethod,
                      sides: [Object3DViewSide]) async throws -> [AIStudioLibrary.Object3DView]? {
        guard !sides.isEmpty else { throw Object3DError("Pick which views to make.") }
        guard method == .qwen || method == .h3Image || method == .mvAdapter else {
            throw Object3DError("Views are made with Qwen Edit, H3 Image or MV-Adapter.")
        }
        guard let source = viewSource(doc) else {
            throw Object3DError("Add a picture first: a concept or a reference to make views from.")
        }
        let sides = Object3DViewSide.allCases.filter { sides.contains($0) }
        let n = sides.count
        let tasks: [String]
        switch method {
        case .qwen: tasks = Array(repeating: "qwen-image-edit", count: n)
        case .h3Image: tasks = Array(repeating: "h3-image", count: n)
        default: tasks = ["mv-adapter"]
        }
        let image = doc.url(source.file)
        let title = "Make \(n) view\(n == 1 ? "" : "s")"
        return try await runObjectWork(doc, title: title, jobTitle: "Making views", tasks: tasks) { [self] temp, detail in
            var made: [AIStudioLibrary.Object3DView] = []

            @MainActor func store(_ url: URL, side: Object3DViewSide, jobs: [RemoteJobRecord]?) throws {
                let pic = try objectStore.addPicture(url, to: .views, of: doc.id)
                let old = doc.project.setView(AIStudioLibrary.Object3DView(side: side, file: pic.file, method: method, from: source.id))
                removeOldViewFile(old, keeping: pic.file, in: doc)
                made.append(doc.project.view(side) ?? AIStudioLibrary.Object3DView(side: side, file: pic.file, method: method, from: source.id))
                if let jobs { doc.project.costSpent += recordGPUJobs(jobs) ?? 0 }
                saveObject3D(doc)
            }
            func graph(_ node: GraphNode) -> Graph {
                Graph(nodes: [
                    GraphNode(id: "source", type: "LoadImage", inputs: ["path": .value(.string(image.path))]),
                    node,
                    GraphNode(id: "save", type: "SaveImage", inputs: [
                        "image": .link(node: "views", output: "image"),
                        "directory": .value(.string(temp.path)),
                        "filename_prefix": .value(.string("view")),
                    ]),
                ])
            }
            func savedImage(_ outputs: [EngineOutput]) throws -> URL {
                guard let url = outputs.first(where: { $0.kind == .image && $0.url != nil })?.url else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the server returned no picture"])
                }
                return url
            }

            if method == .mvAdapter {
                let node = GraphNode(id: "views", type: "RemoteMVAdapter", inputs: [
                    "image": .link(node: "source", output: "image"),
                    "azimuths": .value(.string(sides.map { String(Object3DViewPrompts.azimuth($0)) }.joined(separator: ","))),
                    "seed": .value(.int(Int.random(in: 0...Int(UInt32.max)))),
                ])
                let (outputs, jobs) = try await runHeadlessGraph(graph: graph(node), title: "\(doc.project.name): \(title)",
                                                                 progress: detail)
                try Task.checkCancellation()
                let strip = try savedImage(outputs)
                guard let src = CGImageSourceCreateWithURL(strip as CFURL, nil),
                      let whole = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "the strip couldn't be read"])
                }
                let parts = RemoteMVAdapterNode.splitStrip(whole)
                guard parts.count == n else { throw Object3DError("MV-Adapter returned \(parts.count) views, not \(n).") }
                var files: [URL] = []
                for (i, part) in parts.enumerated() {
                    let u = temp.appendingPathComponent("view-part-\(i).png")
                    guard let dest = CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    CGImageDestinationAddImage(dest, part, nil)
                    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
                    files.append(u)
                }
                for (i, side) in sides.enumerated() { try store(files[i], side: side, jobs: i == 0 ? jobs : nil) }
                return made
            }

            for (i, side) in sides.enumerated() {
                try Task.checkCancellation()
                var inputs: [String: NodeInput] = ["seed": .value(.int(Int.random(in: 0...Int(UInt32.max))))]
                let node: GraphNode
                if method == .qwen {
                    inputs["image1"] = .link(node: "source", output: "image")
                    inputs["prompt"] = .value(.string(Object3DViewPrompts.qwen(side)))
                    inputs["angles"] = .value(.double(1.0))
                    inputs["fast"] = .value(.bool(true))
                    node = GraphNode(id: "views", type: "RemoteQwenImageEdit", inputs: inputs)
                } else {
                    inputs[RemoteH3ImageNode.pictures[0]] = .link(node: "source", output: "image")
                    inputs["prompt"] = .value(.string(Object3DViewPrompts.h3Image(side)))
                    inputs["width"] = .value(.int(1024))
                    inputs["height"] = .value(.int(1024))
                    node = GraphNode(id: "views", type: "RemoteH3Image", inputs: inputs)
                }
                let (outputs, jobs) = try await runHeadlessGraph(graph: graph(node), title: "\(doc.project.name): \(title)") { line in
                    detail("View \(i + 1) of \(n) · \(line)")
                }
                try Task.checkCancellation()
                try store(try savedImage(outputs), side: side, jobs: jobs)
            }
            return made
        }
    }

    /// Deletes a replaced view's file when it's one of the object's own views/ files (a concept view points at the
    /// concept's file, which stays).
    private func removeOldViewFile(_ old: AIStudioLibrary.Object3DView?, keeping: String?, in doc: Object3DDocument) {
        guard let old, old.file.hasPrefix("views/"), old.file != keeping else { return }
        objectStore.removeFile(old.file, of: doc.id)
    }

    func setOwnView(_ url: URL, side: Object3DViewSide, in doc: Object3DDocument) {
        do {
            let pic = try objectStore.addPicture(url, to: .views, of: doc.id)
            let old = doc.project.setView(AIStudioLibrary.Object3DView(side: side, file: pic.file, method: .own, from: nil))
            removeOldViewFile(old, keeping: pic.file, in: doc)
            saveObject3D(doc)
        } catch {
            doc.error = "Couldn't add \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    package func useConceptAsFront(_ doc: Object3DDocument) {
        guard let concept = doc.project.concept else { doc.error = "Choose a concept first."; return }
        useConceptAsView(concept.id, side: .front, in: doc)
    }

    func useConceptAsView(_ conceptID: UUID, side: Object3DViewSide, in doc: Object3DDocument) {
        guard let concept = doc.project.concepts.first(where: { $0.id == conceptID }) else {
            doc.error = "There is no such concept."
            return
        }
        let old = doc.project.setView(AIStudioLibrary.Object3DView(side: side, file: concept.file, method: .concept, from: concept.id))
        removeOldViewFile(old, keeping: concept.file, in: doc)
        saveObject3D(doc)
    }

    package func removeView(_ side: Object3DViewSide, from doc: Object3DDocument) {
        if let old = doc.project.removeView(side), old.file.hasPrefix("views/") {
            objectStore.removeFile(old.file, of: doc.id)
        }
        saveObject3D(doc)
    }

    package func setMultiView(_ on: Bool, in doc: Object3DDocument) {
        doc.project.multiView = on
        saveObject3D(doc)
    }
}
