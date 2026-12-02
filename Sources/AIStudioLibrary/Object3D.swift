import Foundation
import Retopo

/// A picture an object keeps: a reference (look) or a concept (what gets modelled).
public struct Object3DPicture: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Relative to the object's folder: "references/<id>.png" or "concepts/<id>.jpg".
    public var file: String
    public var added: Date
    /// Where it came from: the dropped file's name, "generation", or (concepts) the prompt that drew it.
    public var source: String?

    public init(id: UUID = UUID(), file: String, added: Date = Date(), source: String? = nil) {
        self.id = id
        self.file = file
        self.added = added
        self.source = source
    }

    private enum CodingKeys: String, CodingKey { case id, file, added, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        file = try c.decode(String.self, forKey: .file)
        added = try c.decodeIfPresent(Date.self, forKey: .added) ?? Date()
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

/// A note on a spot of the model ("the handle is melted here").
public struct Object3DPin: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// The spot, in the model's own coordinates (metres, Y up): 3 numbers.
    public var position: [Double]
    /// The surface normal there: 3 numbers.
    public var normal: [Double]
    public var note: String
    public var resolved: Bool
    public var created: Date

    public init(id: UUID = UUID(), position: [Double], normal: [Double] = [0, 1, 0], note: String = "",
                resolved: Bool = false, created: Date = Date()) {
        self.id = id
        self.position = position
        self.normal = normal
        self.note = note
        self.resolved = resolved
        self.created = created
    }

    private enum CodingKeys: String, CodingKey { case id, position, normal, note, resolved, created }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        position = try c.decodeIfPresent([Double].self, forKey: .position) ?? [0, 0, 0]
        normal = try c.decodeIfPresent([Double].self, forKey: .normal) ?? [0, 1, 0]
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        resolved = try c.decodeIfPresent(Bool.self, forKey: .resolved) ?? false
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
    }
}

/// Which way a view looks at the object, in Hunyuan3D-2mv's order: front, then the object turned 90° at a time.
/// "left" shows the object's profile facing left in the picture (Hunyuan3D-2mv's "left"), "right" facing right.
public enum Object3DViewSide: String, Codable, Sendable, CaseIterable, Identifiable {
    case front, left, back, right
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .front: "Front"
        case .left: "Left"
        case .back: "Back"
        case .right: "Right"
        }
    }
}

/// How a view picture was made.
public enum Object3DViewMethod: String, Codable, Sendable, CaseIterable {
    case qwen       // Qwen-Image-Edit with the multi-angle LoRA
    case h3Image    // MiniMax H3 Image with the concept as <Picture 1>
    case mvAdapter  // MV-Adapter, all views in one pass
    case concept    // the concept itself (front only)
    case own        // a picture the user chose
    public var title: String {
        switch self {
        case .qwen: "Qwen Edit"
        case .h3Image: "H3 Image"
        case .mvAdapter: "MV-Adapter"
        case .concept: "Concept"
        case .own: "Your picture"
        }
    }
}

/// One view picture of the object (at most one per side).
public struct Object3DView: Codable, Sendable, Equatable, Identifiable {
    public var side: Object3DViewSide
    public var id: Object3DViewSide { side }
    /// Relative to the object's folder: "views/<uuid>.png" (or the concept's own file for `.concept`).
    public var file: String
    public var method: Object3DViewMethod
    public var made: Date
    /// The concept (or reference) picture it was made from; nil for `.own`.
    public var from: UUID?

    public init(side: Object3DViewSide, file: String, method: Object3DViewMethod, made: Date = Date(), from: UUID? = nil) {
        self.side = side
        self.file = file
        self.method = method
        self.made = made
        self.from = from
    }
}

/// One model in the object's history.
public struct Object3DVersion: Codable, Sendable, Equatable, Identifiable {
    public enum Origin: String, Codable, Sendable { case generated, retextured, adjusted, imported }

    /// 1, 2, 3… (never reused).
    public var number: Int
    public var id: Int { number }
    /// Relative to the object's folder: "v3/model.glb".
    public var glb: String
    /// "v3/model.usdz" (what the viewer shows); nil when there is none.
    public var usdz: String?
    /// The version it was made from.
    public var parent: Int?
    public var origin: Origin
    /// One line: "From concept 2", "Height 120 cm · pivot at the bottom", "Imported chair.glb".
    public var note: String
    /// The picture it was made from (relative file), for generated and retextured versions.
    public var picture: String?
    public var made: Date
    public var faces: Int?
    public var vertices: Int?
    /// Quad count when this version is a quad remesh (`faces` is then the triangle count).
    public var quads: Int?
    public var textured: Bool?
    /// Width, height, depth in metres (the x, y, z extents).
    public var size: [Double]?
    public var costUSD: Double?
    public var pins: [Object3DPin]
    /// Guide loops the quad remesh follows (in the model's own space); nil = none.
    public var guides: GuideCurves?
    /// Detail stamps the quad remesh follows (in the model's own space); nil = none.
    public var density: DensityPaint?
    /// The sides a generated/retextured version was made from (e.g. ["front", "left", "back", "right"]); nil for older/single-picture versions.
    public var pictureViews: [String]?

    public init(number: Int, glb: String, usdz: String? = nil, parent: Int? = nil, origin: Origin, note: String = "",
                picture: String? = nil, made: Date = Date(), faces: Int? = nil, vertices: Int? = nil,
                quads: Int? = nil, textured: Bool? = nil, size: [Double]? = nil, costUSD: Double? = nil, pins: [Object3DPin] = [],
                pictureViews: [String]? = nil, guides: GuideCurves? = nil, density: DensityPaint? = nil) {
        self.guides = guides
        self.density = density
        self.pictureViews = pictureViews
        self.quads = quads
        self.number = number
        self.glb = glb
        self.usdz = usdz
        self.parent = parent
        self.origin = origin
        self.note = note
        self.picture = picture
        self.made = made
        self.faces = faces
        self.vertices = vertices
        self.textured = textured
        self.size = size
        self.costUSD = costUSD
        self.pins = pins
    }

    private enum CodingKeys: String, CodingKey {
        case number, glb, usdz, parent, origin, note, picture, made, faces, vertices, quads, textured, size, costUSD, pins, pictureViews, guides, density
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        glb = try c.decode(String.self, forKey: .glb)
        usdz = try c.decodeIfPresent(String.self, forKey: .usdz)
        parent = try c.decodeIfPresent(Int.self, forKey: .parent)
        origin = try c.decodeIfPresent(Origin.self, forKey: .origin) ?? .imported
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        picture = try c.decodeIfPresent(String.self, forKey: .picture)
        made = try c.decodeIfPresent(Date.self, forKey: .made) ?? Date()
        faces = try c.decodeIfPresent(Int.self, forKey: .faces)
        vertices = try c.decodeIfPresent(Int.self, forKey: .vertices)
        quads = try c.decodeIfPresent(Int.self, forKey: .quads)
        textured = try c.decodeIfPresent(Bool.self, forKey: .textured)
        size = try c.decodeIfPresent([Double].self, forKey: .size)
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD)
        pins = try c.decodeIfPresent([Object3DPin].self, forKey: .pins) ?? []
        pictureViews = try c.decodeIfPresent([String].self, forKey: .pictureViews)
        guides = try c.decodeIfPresent(GuideCurves.self, forKey: .guides)
        density = try c.decodeIfPresent(DensityPaint.self, forKey: .density)
    }
}

/// A 3D object workspace: one object, its pictures and its versions.
public struct Object3DProject: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// What the object is, in the user's words (the agent's brief).
    public var brief: String
    public var created: Date
    public var modified: Date
    public var references: [Object3DPicture]
    public var concepts: [Object3DPicture]
    public var chosenConcept: UUID?
    public var versions: [Object3DVersion]
    /// The version on screen, which the next change starts from (nil: none yet).
    public var current: Int?
    /// What this object's cloud jobs have cost so far, USD.
    public var costSpent: Double
    /// The object's agent chat (a chat in the chat store, hidden from the Sessions list).
    public var chatID: UUID?
    /// The object's view pictures (at most one per side, in `Object3DViewSide.allCases` order).
    public var views: [Object3DView]
    /// The opt-in "Multi-view" switch for Make 3D / Redo Texture.
    public var multiView: Bool

    public init(id: UUID = UUID(), name: String = "Untitled Object", brief: String = "", created: Date = Date(),
                modified: Date? = nil, references: [Object3DPicture] = [], concepts: [Object3DPicture] = [],
                chosenConcept: UUID? = nil, versions: [Object3DVersion] = [], current: Int? = nil,
                costSpent: Double = 0, chatID: UUID? = nil, views: [Object3DView] = [], multiView: Bool = false) {
        self.views = views
        self.multiView = multiView
        self.id = id
        self.name = name
        self.brief = brief
        self.created = created
        self.modified = modified ?? created
        self.references = references
        self.concepts = concepts
        self.chosenConcept = chosenConcept
        self.versions = versions
        self.current = current
        self.costSpent = costSpent
        self.chatID = chatID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, brief, created, modified, references, concepts, chosenConcept, versions, current, costSpent, chatID, views, multiView
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Untitled Object"
        brief = try c.decodeIfPresent(String.self, forKey: .brief) ?? ""
        let made = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        created = made
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? made
        references = try c.decodeIfPresent([Object3DPicture].self, forKey: .references) ?? []
        concepts = try c.decodeIfPresent([Object3DPicture].self, forKey: .concepts) ?? []
        chosenConcept = try c.decodeIfPresent(UUID.self, forKey: .chosenConcept)
        versions = try c.decodeIfPresent([Object3DVersion].self, forKey: .versions) ?? []
        current = try c.decodeIfPresent(Int.self, forKey: .current)
        costSpent = try c.decodeIfPresent(Double.self, forKey: .costSpent) ?? 0
        chatID = try c.decodeIfPresent(UUID.self, forKey: .chatID)
        views = try c.decodeIfPresent([Object3DView].self, forKey: .views) ?? []
        multiView = try c.decodeIfPresent(Bool.self, forKey: .multiView) ?? false
    }

    public func version(_ number: Int) -> Object3DVersion? { versions.first { $0.number == number } }

    /// `current`'s version, else the newest.
    public var currentVersion: Object3DVersion? {
        if let current, let v = version(current) { return v }
        return versions.max { $0.number < $1.number }
    }

    /// The number the next version gets: one more than the highest so far (1 for the first).
    public var nextVersionNumber: Int { (versions.map(\.number).max() ?? 0) + 1 }

    /// The chosen concept (nil when none is chosen or it was removed).
    public var concept: Object3DPicture? {
        guard let chosenConcept else { return nil }
        return concepts.first { $0.id == chosenConcept }
    }

    /// Adds `version` at the end of the history and makes it current. Versions made from an older one don't
    /// remove the newer ones (the history is linear: continue from any version, nothing is lost).
    public mutating func append(_ version: Object3DVersion) {
        versions.append(version)
        current = version.number
    }

    /// The pins of a version (empty when there's no such version).
    public func pins(of number: Int) -> [Object3DPin] { version(number)?.pins ?? [] }

    /// Replaces a version's pins; no-op for an unknown version.
    public mutating func setPins(_ pins: [Object3DPin], of number: Int) {
        guard let i = versions.firstIndex(where: { $0.number == number }) else { return }
        versions[i].pins = pins
    }

    /// The guide curves of a version (empty when there are none or no such version).
    public func guides(of number: Int) -> GuideCurves { version(number)?.guides ?? GuideCurves() }

    /// Replaces a version's guides (nil when empty); no-op for an unknown version.
    public mutating func setGuides(_ guides: GuideCurves, of number: Int) {
        guard let i = versions.firstIndex(where: { $0.number == number }) else { return }
        versions[i].guides = guides.isEmpty ? nil : guides
    }

    /// The detail stamps of a version (empty when there are none or no such version).
    public func density(of number: Int) -> DensityPaint { version(number)?.density ?? DensityPaint() }

    /// Replaces a version's detail stamps (nil when empty); no-op for an unknown version.
    public mutating func setDensity(_ density: DensityPaint, of number: Int) {
        guard let i = versions.firstIndex(where: { $0.number == number }) else { return }
        versions[i].density = density.isEmpty ? nil : density
    }

    /// Removes a reference or concept record by id (clears `chosenConcept` when it was the chosen one);
    /// returns the removed picture so the caller can delete its file.
    @discardableResult public mutating func removePicture(_ id: UUID) -> Object3DPicture? {
        if let i = references.firstIndex(where: { $0.id == id }) { return references.remove(at: i) }
        if let i = concepts.firstIndex(where: { $0.id == id }) {
            if chosenConcept == id { chosenConcept = nil }
            views.removeAll { $0.method == .concept && $0.from == id }
            return concepts.remove(at: i)
        }
        return nil
    }

    public func view(_ side: Object3DViewSide) -> Object3DView? { views.first { $0.side == side } }

    /// Sets the view of `view.side`, replacing (and returning) the old one so the caller can delete its file
    /// when it's under views/; keeps `views` in `Object3DViewSide.allCases` order.
    @discardableResult public mutating func setView(_ view: Object3DView) -> Object3DView? {
        var old: Object3DView?
        if let i = views.firstIndex(where: { $0.side == view.side }) { old = views[i]; views[i] = view } else { views.append(view) }
        let order = Object3DViewSide.allCases
        views.sort { (order.firstIndex(of: $0.side) ?? 0) < (order.firstIndex(of: $1.side) ?? 0) }
        return old
    }

    @discardableResult public mutating func removeView(_ side: Object3DViewSide) -> Object3DView? {
        guard let i = views.firstIndex(where: { $0.side == side }) else { return nil }
        return views.remove(at: i)
    }

    /// The views other than front, in order.
    public var sideViews: [Object3DView] { views.filter { $0.side != .front } }

    /// Whether Make 3D sends views.
    public var usesViews: Bool { multiView && !sideViews.isEmpty }
}

/// An object in the list, without everything in it.
public struct Object3DSummary: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var versions: Int
    public var modified: Date
    /// The current version's USDZ (absolute), for a rendered thumbnail; nil when it has none.
    public var model: URL?
    /// The chosen concept, else the first reference (absolute); nil when there are none.
    public var picture: URL?

    public init(id: UUID, name: String, versions: Int, modified: Date, model: URL? = nil, picture: URL? = nil) {
        self.id = id
        self.name = name
        self.versions = versions
        self.modified = modified
        self.model = model
        self.picture = picture
    }
}

/// 3D objects on disk: `<root>/<id>/object.json`, with `references/`, `concepts/` and `v1/`, `v2/`… beside it.
public struct Object3DStore: Sendable {
    public enum PictureFolder: String, Sendable { case references, concepts, views }

    public let root: URL

    public init(root: URL) { self.root = root }

    public func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    public func file(_ id: UUID) -> URL { folder(id).appendingPathComponent("object.json") }

    /// A file of the object, from its path relative to the object's folder.
    public func url(_ id: UUID, relative: String) -> URL { folder(id).appendingPathComponent(relative) }

    public func versionFolder(_ id: UUID, _ number: Int) -> URL {
        folder(id).appendingPathComponent("v\(number)", isDirectory: true)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .deferredToDate  // exact (reference-date seconds): a reload compares equal
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .deferredToDate
        return d
    }()

    public func save(_ project: Object3DProject) throws {
        try FileManager.default.createDirectory(at: folder(project.id), withIntermediateDirectories: true)
        try Self.encoder.encode(project).write(to: file(project.id), options: .atomic)
    }

    public func load(_ id: UUID) throws -> Object3DProject {
        try Self.decoder.decode(Object3DProject.self, from: Data(contentsOf: file(id)))
    }

    /// Every object, newest change first. Folders without a readable `object.json` are skipped.
    public func list() -> [Object3DSummary] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir -> Object3DSummary? in
            guard let id = UUID(uuidString: dir.lastPathComponent), let p = try? load(id) else { return nil }
            func existing(_ relative: String?) -> URL? {
                guard let relative else { return nil }
                let u = url(id, relative: relative)
                return FileManager.default.fileExists(atPath: u.path) ? u : nil
            }
            return Object3DSummary(id: p.id, name: p.name, versions: p.versions.count, modified: p.modified,
                                   model: existing(p.currentVersion?.usdz),
                                   picture: existing((p.concept ?? p.references.first)?.file))
        }
        .sorted { $0.modified > $1.modified }
    }

    /// Moves the object's folder to the Trash (or deletes it when there's no Trash, as in tests).
    public func delete(_ id: UUID, useTrash: Bool = true) throws {
        let dir = folder(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        if useTrash { try FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        else { try FileManager.default.removeItem(at: dir) }
    }

    /// Copies a picture file into references/ or concepts/ as "<new uuid>.<source extension lowercased>"
    /// (extension "png" when the source has none) and returns its record (`source` defaults to the file's name).
    public func addPicture(_ source: URL, to folder: PictureFolder, of id: UUID, note: String? = nil) throws -> Object3DPicture {
        let pictureID = UUID()
        let ext = source.pathExtension.isEmpty ? "png" : source.pathExtension.lowercased()
        let relative = "\(folder.rawValue)/\(pictureID.uuidString).\(ext)"
        let target = url(id, relative: relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target)
        return Object3DPicture(id: pictureID, file: relative, source: note ?? source.lastPathComponent)
    }

    /// Copies a model into v<number>/model.glb, and its USDZ to v<number>/model.usdz when `usdz` is given
    /// (replacing files already there); returns the relative paths ("v3/model.glb", "v3/model.usdz" or nil).
    public func storeModel(glb: URL, usdz: URL?, of id: UUID, version number: Int) throws -> (glb: String, usdz: String?) {
        let dir = versionFolder(id, number)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func copy(_ source: URL, as name: String) throws {
            let target = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: source, to: target)
        }
        try copy(glb, as: "model.glb")
        if let usdz { try copy(usdz, as: "model.usdz") }
        return ("v\(number)/model.glb", usdz == nil ? nil : "v\(number)/model.usdz")
    }

    /// Deletes a picture's file (no error when it's already gone).
    public func removeFile(_ relative: String, of id: UUID) {
        try? FileManager.default.removeItem(at: url(id, relative: relative))
    }
}
