import Foundation
import Retopo

/// Symmetry as the user picks it.
public enum SymmetryChoice: String, Sendable, Codable, CaseIterable { case off, auto, x, y, z }

/// What the remesh popover and the agent tool set.
public struct RetopoSettings: Sendable, Equatable, Codable {
    public var targetQuads = 10_000
    public var sharpEdges = true
    public var normalMap = true
    public var symmetry: SymmetryChoice = .off
    public var textureSize = 2048
    /// Curves the quad edges follow (drawn on the shown version, or found earlier by CharacterLoops).
    public var guides = GuideCurves()
    /// Find face and body loops (eyes, mouth, folds, neck, shoulders, elbows, knees) on renders before remeshing and
    /// add them to `guides` (replacing found ones already there; drawn ones are kept).
    public var characterLoops = false
    public static let quadRange = 500...50_000
    public init(targetQuads: Int = 10_000, sharpEdges: Bool = true, normalMap: Bool = true,
                symmetry: SymmetryChoice = .off, textureSize: Int = 2048, guides: GuideCurves = .init(),
                characterLoops: Bool = false) {
        self.targetQuads = targetQuads; self.sharpEdges = sharpEdges; self.normalMap = normalMap
        self.symmetry = symmetry; self.textureSize = textureSize; self.guides = guides
        self.characterLoops = characterLoops
    }

    private enum CodingKeys: String, CodingKey {
        case targetQuads, sharpEdges, normalMap, symmetry, textureSize, guides, characterLoops
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RetopoSettings()
        targetQuads = try c.decodeIfPresent(Int.self, forKey: .targetQuads) ?? d.targetQuads
        sharpEdges = try c.decodeIfPresent(Bool.self, forKey: .sharpEdges) ?? d.sharpEdges
        normalMap = try c.decodeIfPresent(Bool.self, forKey: .normalMap) ?? d.normalMap
        symmetry = try c.decodeIfPresent(SymmetryChoice.self, forKey: .symmetry) ?? d.symmetry
        textureSize = try c.decodeIfPresent(Int.self, forKey: .textureSize) ?? d.textureSize
        guides = try c.decodeIfPresent(GuideCurves.self, forKey: .guides) ?? d.guides
        characterLoops = try c.decodeIfPresent(Bool.self, forKey: .characterLoops) ?? d.characterLoops
    }
}

public enum RetopoStage: String, Sendable, CaseIterable {
    case loading, findingLoops, remeshing, unwrapping, baking, writing
    public var label: String {
        switch self {
        case .loading: return "Loading the model"
        case .findingLoops: return "Finding face and body loops"
        case .remeshing: return "Remeshing into quads"
        case .unwrapping: return "Unwrapping UVs"
        case .baking: return "Baking the textures"
        case .writing: return "Writing the model"
        }
    }
}

public struct RetopoResult: Sendable {
    public var glb: Data
    public var quads: Int, triangles: Int, vertices: Int
    public var symmetry: SymmetryAxis?      // the mirror plane used; nil = none
    public var loops: FoundLoops?           // what CharacterLoops found (characterLoops on)
    public var guides: GuideCurves          // the guides the remesh used
    public var remesh: RemeshReport
    public var unwrap: UnwrapReport
    public var bake: BakeReport
    public var seconds: Double
}

public struct RetopoError: LocalizedError, Equatable {
    public var message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// The whole local retopology: load → weld → quad remesh → unwrap → bake → GLB. A function over value types.
public enum RetopoJob {
    /// The GLB key Model3D.load reads the version info from (MLXDiffusionCore's GLBFile.infoKey; RetopoIO doesn't link
    /// MLXDiffusionCore).
    public static let infoKey = "aistudio.model3d"

    /// The version info Model3D.load decodes (keys match its info struct).
    private struct Info: Codable {
        var faces: Int
        var vertices: Int
        var quads: Int
        var textured: Bool
        var size: [Double]
    }

    public static func run(source url: URL, settings: RetopoSettings,
                           progress: @Sendable (RetopoStage) -> Void = { _ in },
                           isCancelled: @Sendable () -> Bool = { false }) throws -> RetopoResult {
        let t0 = Date()
        progress(.loading)
        let source = try BakeSource.load(url)
        let mesh = PolyMesh(positions: source.positions, triangles: source.triangles).welded()
        if source.triangles.isEmpty || mesh.faceCount == 0 { throw RetopoError("The model has no faces to remesh.") }

        var guides = settings.guides
        var loops: FoundLoops?
        if settings.characterLoops {
            if isCancelled() { throw CancellationError() }
            progress(.findingLoops)
            let found = try CharacterLoops.find(model: url)
            guides.filter { $0.isEmpty }
            guides.append(contentsOf: found.guides)
            loops = found
        }

        if isCancelled() { throw CancellationError() }
        progress(.remeshing)
        var o = RemeshOptions()
        o.targetFaces = min(max(settings.targetQuads, RetopoSettings.quadRange.lowerBound), RetopoSettings.quadRange.upperBound)
        if !settings.sharpEdges { o.field.sharpAngle = 0 }
        switch settings.symmetry {
        case .off: break
        case .auto: o.autoSymmetry = true
        case .x, .y, .z: o.symmetry = SymmetryAxis(rawValue: settings.symmetry.rawValue)
        }
        o.guides = guides
        let (low, report) = QuadRemesher.remesh(mesh, options: o)
        if low.faceCount == 0 { throw RetopoError("The remesh made no quads; the model may be too small or broken.") }

        if isCancelled() { throw CancellationError() }
        progress(.unwrapping)
        var uo = UnwrapOptions(); uo.size = settings.textureSize
        let (layout, ur) = UVUnwrap.unwrap(low, options: uo)

        if isCancelled() { throw CancellationError() }
        progress(.baking)
        var bo = BakeOptions(); bo.size = settings.textureSize; bo.normalMap = settings.normalMap
        let (baked, br) = Baker.bake(low, layout: layout, source: source, options: bo)

        if isCancelled() { throw CancellationError() }
        progress(.writing)
        var lo = [Double](repeating: .infinity, count: 3), hi = [Double](repeating: -.infinity, count: 3)
        for i in 0..<(baked.positions.count / 3) {
            for c in 0..<3 { let v = Double(baked.positions[i * 3 + c]); lo[c] = min(lo[c], v); hi[c] = max(hi[c], v) }
        }
        let triangles = baked.triangles.count / 3, vertices = baked.positions.count / 3
        let info = Info(faces: triangles, vertices: vertices, quads: low.faceCount, textured: true,
                        size: (0..<3).map { hi[$0] - lo[$0] })
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let infoText = String(decoding: try enc.encode(info), as: UTF8.self)
        let glb = try GLBWriter.data(baked, name: "model", assetExtras: [infoKey: infoText])
        return RetopoResult(glb: glb, quads: low.faceCount, triangles: triangles, vertices: vertices,
                            symmetry: report.symmetry, loops: loops, guides: guides, remesh: report, unwrap: ur, bake: br,
                            seconds: Date().timeIntervalSince(t0))
    }
}
