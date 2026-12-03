import Foundation
import Retopo
import simd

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
    /// 0 = even quads; up to 1 = smaller quads where the surface curves, larger on flat parts (same total).
    public var adaptive: Float = 0
    /// Detail painted on the shown version (more or fewer quads in places).
    public var density = DensityPaint()
    /// With characterLoops: quad density on the face found (× quads per area; 1 = no extra), so its loops fit.
    public var faceDetail: Float = 4
    /// Quad layout: field (default) or patches (cleaner loops and fewer poles; falls back to field when it fails).
    public var layout = RemeshLayout.field
    /// Quad edge loops follow the model's creases, and normals are split across them (hard edges).
    public var hardSurface = false
    /// With hardSurface: one support (holding) loop beside each crease on both sides, so subdivision keeps edges sharp.
    public var supportLoops = false
    /// Export plain triangles (quads split along the shorter diagonal) instead of quad pairs, for game engines.
    public var triangles = false
    public static let quadRange = 500...50_000
    public init(targetQuads: Int = 10_000, sharpEdges: Bool = true, normalMap: Bool = true,
                symmetry: SymmetryChoice = .off, textureSize: Int = 2048, guides: GuideCurves = .init(),
                characterLoops: Bool = false, adaptive: Float = 0, density: DensityPaint = .init(), faceDetail: Float = 4) {
        self.targetQuads = targetQuads; self.sharpEdges = sharpEdges; self.normalMap = normalMap
        self.symmetry = symmetry; self.textureSize = textureSize; self.guides = guides
        self.characterLoops = characterLoops
        self.adaptive = adaptive; self.density = density; self.faceDetail = faceDetail
    }

    private enum CodingKeys: String, CodingKey {
        case targetQuads, sharpEdges, normalMap, symmetry, textureSize, guides, characterLoops, adaptive, density, faceDetail, layout, hardSurface, supportLoops, triangles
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
        adaptive = try c.decodeIfPresent(Float.self, forKey: .adaptive) ?? d.adaptive
        density = try c.decodeIfPresent(DensityPaint.self, forKey: .density) ?? d.density
        faceDetail = try c.decodeIfPresent(Float.self, forKey: .faceDetail) ?? d.faceDetail
        layout = try c.decodeIfPresent(RemeshLayout.self, forKey: .layout) ?? d.layout
        hardSurface = try c.decodeIfPresent(Bool.self, forKey: .hardSurface) ?? d.hardSurface
        supportLoops = try c.decodeIfPresent(Bool.self, forKey: .supportLoops) ?? d.supportLoops
        triangles = try c.decodeIfPresent(Bool.self, forKey: .triangles) ?? d.triangles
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

    /// A detail stamp over the face CharacterLoops found: centred on the eyes and mouth, reaching 1.8× their spread.
    public static func faceStamp(_ found: FoundLoops) -> (centre: SIMD3<Float>, radius: Float)? {
        guard let l = found.landmarks["eye.left"], let r = found.landmarks["eye.right"], let m = found.landmarks["mouth"] else { return nil }
        let c = (l + r + m) / 3
        let spread = max(distance(l, r), distance(l, m), distance(r, m))
        guard spread > 0 else { return nil }
        return (c, 1.8 * spread)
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
        var density = settings.density
        var loops: FoundLoops?
        if settings.characterLoops {
            if isCancelled() { throw CancellationError() }
            progress(.findingLoops)
            let found = try CharacterLoops.find(model: url)
            guides.filter { $0.isEmpty }
            guides.append(contentsOf: found.guides)
            loops = found
            if settings.faceDetail > 1, let stamp = faceStamp(found) {
                density.append(stamp.centre, radius: stamp.radius, factor: settings.faceDetail)
            }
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
        o.density.adaptive = min(max(settings.adaptive, 0), 1)
        o.density.thickness = false   // bench 2026-12-02: more holes, no fewer folds
        o.density.paint = density
        o.layout = settings.layout
        o.hardSurface.enabled = settings.hardSurface
        o.hardSurface.supportLoops = settings.hardSurface && settings.supportLoops ? 1 : 0
        let (low, report) = QuadRemesher.remesh(mesh, options: o)
        if low.faceCount == 0 { throw RetopoError("The remesh made no quads; the model may be too small or broken.") }

        return try finish(low: low, source: source, settings: settings, remesh: report, guides: guides, loops: loops,
                          symmetry: report.symmetry, started: t0, progress: progress, isCancelled: isCancelled)
    }

    /// For a hand-edited cage: loads the source and finishes.
    public static func finish(low: PolyMesh, source url: URL, settings: RetopoSettings,
                              progress: @Sendable (RetopoStage) -> Void = { _ in },
                              isCancelled: @Sendable () -> Bool = { false }) throws -> RetopoResult {
        let started = Date()
        progress(.loading)
        let source = try BakeSource.load(url)
        return try finish(low: low, source: source, settings: settings, started: started, progress: progress, isCancelled: isCancelled)
    }

    /// Unwrap, bake and write the GLB for a low-poly cage (quads, triangles or n-gons; a mixed cage bakes as fan
    /// triangles without quadPairs).
    public static func finish(low: PolyMesh, source: BakeSource, settings: RetopoSettings, remesh: RemeshReport = RemeshReport(),
                              guides: GuideCurves = GuideCurves(), loops: FoundLoops? = nil, symmetry: SymmetryAxis? = nil,
                              started t0: Date = Date(),
                              progress: @Sendable (RetopoStage) -> Void = { _ in },
                              isCancelled: @Sendable () -> Bool = { false }) throws -> RetopoResult {
        if low.faceCount == 0 { throw RetopoError("The cage has no faces.") }
        if isCancelled() { throw CancellationError() }
        progress(.unwrapping)
        var uo = UnwrapOptions(); uo.size = settings.textureSize
        let (layout, ur) = UVUnwrap.unwrap(low, options: uo)

        if isCancelled() { throw CancellationError() }
        progress(.baking)
        var bo = BakeOptions(); bo.size = settings.textureSize; bo.normalMap = settings.normalMap
        bo.hardAngle = settings.hardSurface ? 40 : nil
        bo.triangles = settings.triangles
        let (baked, br) = Baker.bake(low, layout: layout, source: source, options: bo)

        if isCancelled() { throw CancellationError() }
        progress(.writing)
        var lo = [Double](repeating: .infinity, count: 3), hi = [Double](repeating: -.infinity, count: 3)
        for i in 0..<(baked.positions.count / 3) {
            for c in 0..<3 { let v = Double(baked.positions[i * 3 + c]); lo[c] = min(lo[c], v); hi[c] = max(hi[c], v) }
        }
        var quadCount = 0
        if !settings.triangles { for f in 0..<low.faceCount where low.faceSize(f) == 4 { quadCount += 1 } }
        let triangles = baked.triangles.count / 3, vertices = baked.positions.count / 3
        let info = Info(faces: triangles, vertices: vertices, quads: quadCount, textured: true,
                        size: (0..<3).map { hi[$0] - lo[$0] })
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let infoText = String(decoding: try enc.encode(info), as: UTF8.self)
        let glb = try GLBWriter.data(baked, name: "model", assetExtras: [infoKey: infoText])
        return RetopoResult(glb: glb, quads: low.faceCount, triangles: triangles, vertices: vertices,
                            symmetry: symmetry, loops: loops, guides: guides, remesh: remesh, unwrap: ur, bake: br,
                            seconds: Date().timeIntervalSince(t0))
    }
}
