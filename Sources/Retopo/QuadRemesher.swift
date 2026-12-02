import Foundation
import simd

/// A mirror plane through the model: x = left–right, y = top–bottom, z = front–back (glTF: Y up).
public enum SymmetryAxis: String, Sendable, Codable, CaseIterable {
    case x, y, z
    public var index: Int { switch self { case .x: 0; case .y: 1; case .z: 2 } }
}

public struct RemeshOptions: Sendable, Equatable {
    public var targetFaces = 5000
    /// The dense working mesh gets edges of scale / fieldResolution (Instant Meshes wants mesh edges well under the
    /// lattice spacing so no lattice edge is skipped).
    public var fieldResolution: Float = 2
    /// Extract at twice the quad size, then split every face into quads once (Instant Meshes' pure-quad mode): no
    /// triangles, and each leftover triangle costs one valence-3 vertex at four times the vertex count.
    public var pureQuads = true
    /// Tangential smoothing rounds after the subdivision (pureQuads).
    public var subdivisionSmoothing = 2
    /// When the first extraction misses the target face count by more than this fraction, rescale the lattice and
    /// redo the position field and extraction once (cheap: the dense mesh and direction field are kept).
    public var calibrationTolerance: Float = 0.03
    /// Rebuild the surface when SurfaceRebuild.needed says so (broken or very noisy input).
    public var autoRebuild = true
    /// Remesh one side of this plane and mirror it, so the result is exactly symmetric. nil = no symmetry.
    public var symmetry: SymmetryAxis? = nil
    /// Pick the axis whose mirror fits the model best (symmetry is then that axis, or none when nothing fits).
    public var autoSymmetry = false
    public var rebuild = RebuildOptions()
    public var field = FieldOptions()
    public var position = PositionOptions()
    public var extract = QuadExtractOptions()
    public init() {}
}

public struct RemeshReport: Sendable, Codable, Equatable {
    public var cleanup = CleanupReport()
    public var rebuilt = false
    public var symmetry: SymmetryAxis? = nil    // the mirror plane used (nil = none)
    public var symmetryOffset: Float = 0        // the plane's position along the axis
    public var rebuild: RebuildReport?
    public var scale: Float = 0                 // lattice spacing (target quad edge), after calibration
    public var calibration: Float = 1           // scale change from the face-count calibration (1 = none)
    public var denseVertices = 0
    public var field = FieldReport()
    public var position = PositionReport()
    public var extract = QuadExtractReport()
    public var cleanupSeconds = 0.0, rebuildSeconds = 0.0, resampleSeconds = 0.0, seconds = 0.0
    public init() {}
}

/// The automatic quad remesher: clean (and rebuild when needed) → even dense resample at half the quad size →
/// direction field → position field → quad extraction projected onto the cleaned surface.
public enum QuadRemesher {
    public static func remesh(_ source: PolyMesh, options: RemeshOptions = .init()) -> (mesh: PolyMesh, report: RemeshReport) {
        let t0 = Date()
        var report = RemeshReport()
        let (clean, cr) = MeshCleanup.clean(source)
        report.cleanup = cr
        report.cleanupSeconds = cr.seconds
        var base = clean
        if options.autoRebuild && SurfaceRebuild.needed(clean, cleanup: cr) {
            let (rebuilt, rr) = SurfaceRebuild.rebuild(clean, options: options.rebuild)
            base = rebuilt
            report.rebuilt = true
            report.rebuild = rr
            report.rebuildSeconds = rr.seconds
        }
        base = base.compacted()
        guard base.triangleSlots > 0 else { report.seconds = Date().timeIntervalSince(t0); return (PolyMesh(), report) }

        var area = 0.0
        for t in 0..<base.triangleSlots {
            let p0 = base.position(base.tris[t * 3]), p1 = base.position(base.tris[t * 3 + 1]), p2 = base.position(base.tris[t * 3 + 2])
            area += Double(length(cross(p1 - p0, p2 - p0))) * 0.5
        }
        let scale = Float((area / Double(max(options.targetFaces, 1))).squareRoot())
        report.scale = scale

        let reference = SurfaceIndex(positions: base.positions, triangles: base.tris)
        var ro = ResampleOptions()
        ro.targetEdgeLength = scale / max(options.fieldResolution, 0.5)
        let (dense, rs) = Resampler.isotropic(base, reference: reference, options: ro)
        report.resampleSeconds = rs.seconds
        report.denseVertices = dense.vertexCount

        let th = Date()
        let h = FieldHierarchy.build(dense, options: options.field)
        let hierarchySeconds = Date().timeIntervalSince(th)
        let (field, fr0) = OrientationField.solve(h, mesh: dense, options: options.field)
        var fr = fr0
        fr.hierarchySeconds = hierarchySeconds
        report.field = fr
        var latticeScale = options.pureQuads ? scale * 2 : scale
        var (origins, pr) = PositionField.solve(h, directions: field.directions, scale: latticeScale, options: options.position)
        var (quads, er) = QuadExtract.extract(h.levels[0], directions: field.directions, origins: origins, scale: latticeScale,
                                              reference: reference, options: options.extract)
        // faces after the optional subdivision: one quad per polygon corner
        func finalFaces(_ m: PolyMesh) -> Int { options.pureQuads ? m.faceVerts.count : m.faceCount }
        let got = finalFaces(quads)
        if got > 0 {
            let ratio = Float(got) / Float(max(options.targetFaces, 1))
            if abs(ratio - 1) > options.calibrationTolerance {
                let factor = ratio.squareRoot()                 // faces scale with 1 / spacing²
                latticeScale *= factor
                report.calibration = factor
                let secondsBefore = pr.seconds, extractBefore = er.seconds
                (origins, pr) = PositionField.solve(h, directions: field.directions, scale: latticeScale, options: options.position)
                (quads, er) = QuadExtract.extract(h.levels[0], directions: field.directions, origins: origins, scale: latticeScale,
                                                  reference: reference, options: options.extract)
                pr.seconds += secondsBefore; er.seconds += extractBefore
            }
        }
        report.scale = options.pureQuads ? latticeScale / 2 : latticeScale
        report.position = pr
        if options.pureQuads {
            quads = QuadExtract.subdivide(quads)
            QuadExtract.smooth(&quads, rounds: options.subdivisionSmoothing)
            if quads.vertexCount > 0 { quads.positions = reference.closestPoints(quads.positions).points }
            er.vertices = quads.vertexCount; er.faces = quads.faceCount
            er.quads = quads.faceCount; er.triangles = 0; er.polygons = 0
        }
        report.extract = er
        report.seconds = Date().timeIntervalSince(t0)
        return (quads, report)
    }
}
