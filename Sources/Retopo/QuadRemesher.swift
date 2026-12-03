import Foundation
import simd

/// A mirror plane through the model: x = left–right, y = top–bottom, z = front–back (glTF: Y up).
public enum SymmetryAxis: String, Sendable, Codable, CaseIterable {
    case x, y, z
    public var index: Int { switch self { case .x: 0; case .y: 1; case .z: 2 } }
}

/// How the quads are laid out: `field` = Instant-Meshes-style extraction from the position field (robust, more
/// poles); `patches` = QuadWild-style patch layout traced from the field's singularities (poles only there; falls back
/// to `field` when the layout fails).
public enum RemeshLayout: String, Sendable, Codable, CaseIterable { case field, patches }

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
    /// Curves the quad edges should follow (drawn by the user or found by CharacterLoops). Empty = none.
    public var guides = GuideCurves()
    public var guide = GuideOptions()
    /// Uneven quad sizes: adaptive to curvature, thin parts, painted detail. Default: even.
    public var density = DensityOptions()
    public var layout = RemeshLayout.field
    public var patch = LayoutOptions()
    /// Patch layout: its own dense mesh with this many edges per quad edge (tracing needs a finer mesh than the
    /// extraction), and a direction field solved on a Taubin-smoothed copy (this many passes) so small bumps don't
    /// add singularities (QuadWild smooths its input too).
    public var patchResolution: Float = 2
    public var patchFieldSmoothing = 30
    /// The patch layout's quality gate: mean / worst segment stretch (quad count ÷ length in quads, or its inverse).
    public var patchMaxMeanStretch: Float = 1.5
    public var patchMaxWorstStretch: Float = 4
    /// Hard surface: quad edge loops follow the model's creases (found once on the input, then used as guide curves).
    public var hardSurface = HardSurfaceOptions()
    public var rebuild = RebuildOptions()
    public var field = FieldOptions()
    public var position = PositionOptions()
    public var extract = QuadExtractOptions()
    public init() {}
}

/// Creases as guides: crease groups shorter than `minQuads` quads are ignored, polylines are smoothed and resampled
/// at a quarter quad. `resampleCreases` keeps crease edges in the dense resample: off by default, since on the bench
/// (2026-12-03) it nearly doubled the poles and slivers.
public struct HardSurfaceOptions: Sendable, Codable, Equatable {
    public var enabled = false
    public var crease = CreaseOptions()
    public var minQuads: Float = 2
    public var resampleCreases = false
    /// Also put lattice lines (quad edge rows) on the creases; off = the creases steer the directions and the quad
    /// vertices near them are snapped on.
    public var latticeLines = true
    /// Support (holding) loops: this many edge loops cut in beside each crease on both sides, so subdivision keeps the
    /// edge sharp (0 = none). Each is a loop cut through the quad ring next to the crease.
    public var supportLoops = 0
    /// Distance of the support loop from the crease, in quads (clamped to 40 % of each cut edge).
    public var supportWidth: Float = 0.2
    public init() {}
}

public struct RemeshReport: Sendable, Codable, Equatable {
    public var cleanup = CleanupReport()
    public var rebuilt = false
    public var symmetry: SymmetryAxis? = nil    // the mirror plane used (nil = none)
    public var symmetryOffset: Float = 0        // the plane's position along the axis
    public var symmetryErrors: [Float] = []     // auto: each axis's mirror misfit (mean distance ÷ diagonal), x y z
    public var seamVertices = 0                 // vertices shared by the two halves
    public var symmetrySeconds = 0.0
    public var guideCurves = 0                  // guide curves used
    public var guidesSkipped = 0                // guide curves too small (or too close to another) for the quad size
    public var guidedVertices = 0               // dense vertices the guides steered (direction or lattice line)
    public var guideCoverage: Float = 0         // fraction of guide length with a quad edge along it (see GuideField.alignment)
    public var guideDistance: Float = 0         // mean distance from the guides to the nearest quad edge ÷ quad size
    public var creases: CreaseReport? = nil     // hard surface: what Creases.find found
    public var creaseGuides: GuideCurves? = nil // the crease curves the remesh used (after fitting)
    public var creaseCoverage: Float = 0        // like guideCoverage, crease curves only
    public var creaseDistance: Float = 0
    public var supportLoops: SupportLoopReport? = nil   // hard surface with supportLoops > 0
    public var density: DensityReport? = nil    // nil when the sizes were even
    public var patches: PatchQuadsReport? = nil // the patch layout's report when it was tried
    public var layout = RemeshLayout.field      // the layout actually used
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

        // symmetry: remesh the positive side of the plane, mirror it back (the projection surface is that side
        // plus its mirror image, so both halves land on matching surfaces)
        var plane: Symmetry.Plane?
        if options.symmetry != nil || options.autoSymmetry {
            let ts = Date()
            let index = SurfaceIndex(positions: base.positions, triangles: base.tris)
            if let axis = options.symmetry {
                plane = Symmetry.Plane(axis: axis, offset: Symmetry.fit(base, index: index, axis: axis).offset)
            } else {
                let d = Symmetry.detect(base, index: index)
                plane = d.plane
                report.symmetryErrors = d.errors
            }
            report.symmetrySeconds = Date().timeIntervalSince(ts)
        }
        var work = base
        let surface: SurfaceIndex
        if let plane {
            report.symmetry = plane.axis
            report.symmetryOffset = plane.offset
            work = Symmetry.cut(base, plane: plane, snap: scale * 1e-3)
            let both = Symmetry.mirroredSurface(work, plane: plane)
            surface = SurfaceIndex(positions: both.positions, triangles: both.triangles)
        } else {
            surface = SurfaceIndex(positions: base.positions, triangles: base.tris)
        }
        guard work.triangleSlots > 0 else { report.seconds = Date().timeIntervalSince(t0); return (PolyMesh(), report) }
        let reference = plane == nil ? surface : SurfaceIndex(positions: work.positions, triangles: work.tris)
        var ro = ResampleOptions()
        ro.targetEdgeLength = scale / max(options.fieldResolution, 0.5)
        if options.hardSurface.enabled && options.hardSurface.resampleCreases { ro.sharpAngle = options.hardSurface.crease.sharpAngle }
        // uneven quad sizes: a relative edge length per vertex, carried through the resample to the fields
        if options.density.isActive {
            var dopt = options.density
            if let plane { dopt.paint = dopt.paint.withMirror(plane.vector) }
            let (sz, dr) = DensityField.compute(work, index: surface, scale: scale, options: dopt)
            ro.sizes = sz
            report.density = dr
        }
        var (dense, rs, denseSizes) = Resampler.isotropicSized(work, reference: reference, options: ro)
        let sizes: [Float]? = ro.sizes == nil ? nil : denseSizes
        if let plane { Self.snapBorder(&dense, plane: plane, tolerance: 0.25 * ro.targetEdgeLength) }
        report.resampleSeconds = rs.seconds
        report.denseVertices = dense.vertexCount

        // guide curves: split finely, put on the surface (and mirrored with symmetry, so curves on the cut-away side
        // steer the kept half too)
        var lines: GuideLines?
        var positionLines: GuideLines?   // the lattice-line guides (without creases when hardSurface.latticeLines is off)
        var creaseLines: GuideLines?     // the crease curves alone, built like `lines` (support loops find crease edges on them)
        var guides = options.guides
        if options.hardSurface.enabled {
            var co = options.hardSurface.crease
            co.minLength = options.hardSurface.minQuads * scale
            co.spacing = 0.25 * scale
            let (cc, crep) = Creases.find(base, options: co)
            report.creases = crep
            guides.append(contentsOf: cc)
        }
        if !guides.isEmpty {
            // with uneven sizes, each curve is judged against the quad size where it lies
            var curveScales: [Float]?
            if let wsz = ro.sizes {
                let hits = reference.closest(guides.points).triangles
                var cs = [Float](repeating: 1, count: guides.count)
                for c in 0..<guides.count {
                    var sum: Float = 0, n: Float = 0
                    for i in guides.range(c) where hits[i] >= 0 {
                        let t = Int(hits[i])
                        for k in 0..<3 { sum += wsz[Int(work.tris[t * 3 + k])] }
                        n += 3
                    }
                    if n > 0 { cs[c] = sum / n }
                }
                curveScales = cs
            }
            (guides, report.guidesSkipped) = guides.fitting(scale: scale, curveScales: curveScales)
        }
        if !guides.isEmpty {
            let denseEdge = ro.targetEdgeLength
            let band = options.guide.band * scale, snap = options.guide.snap * scale
            var g = GuideLines(guides, spacing: 0.5 * denseEdge, cell: max(band, snap)).projected(onto: surface)
            if let plane { g = g.merged(g.mirrored(plane.vector)) }
            if !g.isEmpty { lines = g }
            report.guideCurves = guides.count
            if options.hardSurface.enabled && !options.hardSurface.latticeLines {
                var pg = guides
                pg.filter { $0 != "crease" }
                positionLines = pg.isEmpty ? nil
                    : GuideLines(pg, spacing: 0.5 * denseEdge, cell: max(band, snap)).projected(onto: surface)
                if let plane, let p = positionLines { positionLines = p.merged(p.mirrored(plane.vector)) }
            } else {
                positionLines = lines
            }
            var cg = guides
            cg.filter { $0 == "crease" }
            if !cg.isEmpty {
                report.creaseGuides = cg
                if options.hardSurface.supportLoops > 0 {
                    var c = GuideLines(cg, spacing: 0.5 * denseEdge, cell: max(band, snap)).projected(onto: surface)
                    if let plane { c = c.merged(c.mirrored(plane.vector)) }
                    creaseLines = c
                }
            }
        }
        let fieldGuides = lines.map {
            FieldHierarchy.Guides(lines: $0, hardRadius: options.guide.hard * ro.targetEdgeLength,
                                  band: options.guide.band * scale, weight: options.guide.weight)
        }

        let th = Date()
        let h = FieldHierarchy.build(dense, options: options.field, guides: fieldGuides)
        report.guidedVertices = h.guidedVertices
        let hierarchySeconds = Date().timeIntervalSince(th)
        let (field, fr0) = OrientationField.solve(h, mesh: dense, options: options.field)
        var fr = fr0
        fr.hierarchySeconds = hierarchySeconds
        report.field = fr

        // position field + extraction at one lattice spacing; with symmetry, the half is mirrored, the seam holes
        // filled, then smoothed and projected as a whole
        func build(_ latticeScale: Float) -> (PolyMesh, PositionReport, QuadExtractReport) {
            var po = options.position, eo = options.extract
            if let plane { po.mirrorPlane = plane.vector; eo.mirrorPlane = plane.vector; eo.smoothing = 0 }
            po.guides = positionLines
            po.sizes = sizes; eo.sizes = sizes
            let (origins, pr) = PositionField.solve(h, directions: field.directions, scale: latticeScale, options: po)
            var (q, er) = QuadExtract.extract(h.levels[0], directions: field.directions, origins: origins, scale: latticeScale,
                                              reference: plane == nil ? reference : nil, options: eo)
            guard let plane else { return (q, pr, er) }
            let tm = Date()
            var (full, joined) = Symmetry.mirror(q, plane: plane, seam: 0.5 * latticeScale)
            report.seamVertices = joined
            let fill = QuadExtract.fillHoles(&full, maxEdges: options.extract.fillHoles,
                                             zipChord: options.extract.zipChord * latticeScale)
            er.filledHoles += fill.filled; er.openLoops = fill.open; er.zippedFaces += fill.zipped
            if options.extract.mergeTriangles { er.mergedTriangles += QuadExtract.mergeTrianglePairs(&full) }
            QuadExtract.compact(&full)
            QuadExtract.smooth(&full, rounds: options.extract.smoothing)
            if full.vertexCount > 0 { full.positions = surface.closestPoints(full.positions).points }
            er.vertices = full.vertexCount; er.faces = full.faceCount
            er.quads = 0; er.triangles = 0; er.polygons = 0
            for f in 0..<full.faceCount {
                switch full.faceSize(f) {
                case 3: er.triangles += 1
                case 4: er.quads += 1
                default: er.polygons += 1
                }
            }
            er.seconds += Date().timeIntervalSince(tm)
            q = full
            return (q, pr, er)
        }
        // patch layout: quads straight from four-sided patches; on failure the usual extraction below
        if options.layout == .patches {
            if plane != nil {
                var pq = PatchQuadsReport(); pq.failure = "symmetry is on"
                report.patches = pq
            } else {
                var ro4 = ro
                ro4.targetEdgeLength = scale / max(options.patchResolution, 1)
                let (dense4, _, sizes4raw) = Resampler.isotropicSized(work, reference: reference, options: ro4)
                let sizes4: [Float]? = ro.sizes == nil ? nil : sizes4raw
                var smoothed = dense4
                Self.taubin(&smoothed, passes: options.patchFieldSmoothing)
                let g4 = lines.map {
                    FieldHierarchy.Guides(lines: $0, hardRadius: options.guide.hard * ro4.targetEdgeLength,
                                          band: options.guide.band * scale, weight: options.guide.weight)
                }
                let h4 = FieldHierarchy.build(smoothed, options: options.field, guides: g4)
                let (field4, _) = OrientationField.solve(h4, mesh: smoothed, options: options.field)
                var lo = options.patch
                if lo.quadSize <= 0 { lo.quadSize = scale }
                let (pm, pq) = PatchQuads.remesh(dense4, normals: h4.levels[0].normals, field: field4, h: scale,
                                                 targetFaces: options.targetFaces, sizes: sizes4, options: lo,
                                                 maxMeanStretch: options.patchMaxMeanStretch,
                                                 maxWorstStretch: options.patchMaxWorstStretch)
                report.patches = pq
                if var quads = pm, quads.faceCount > 0 {
                    QuadExtract.smooth(&quads, rounds: options.subdivisionSmoothing)
                    quads.positions = surface.closestPoints(quads.positions).points
                    if let lines, options.guide.snap > 0 { _ = lines.snap(&quads.positions, tolerance: options.guide.snap * scale) }
                    if let creaseLines {
                        report.supportLoops = Self.supportLoops(&quads, creases: creaseLines, scale: scale, options: options.hardSurface,
                                                                surface: surface)
                    }
                    report.layout = .patches
                    report.scale = scale
                    var er = QuadExtractReport()
                    er.vertices = quads.vertexCount; er.faces = quads.faceCount; er.quads = quads.faceCount
                    report.extract = er
                    if !guides.isEmpty {
                        let a = GuideField.alignment(quads, guides: guides, scale: scale)
                        report.guideCoverage = a.coverage; report.guideDistance = a.distance
                    }
                    if let cg = report.creaseGuides {
                        let a = GuideField.alignment(quads, guides: cg, scale: scale)
                        report.creaseCoverage = a.coverage; report.creaseDistance = a.distance
                    }
                    report.seconds = Date().timeIntervalSince(t0)
                    return (quads, report)
                }
            }
        }

        var latticeScale = options.pureQuads ? scale * 2 : scale
        var (quads, pr, er) = build(latticeScale)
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
                (quads, pr, er) = build(latticeScale)
                pr.seconds += secondsBefore; er.seconds += extractBefore
            }
        }
        report.scale = options.pureQuads ? latticeScale / 2 : latticeScale
        report.position = pr
        if options.pureQuads {
            quads = QuadExtract.subdivide(quads)
            QuadExtract.smooth(&quads, rounds: options.subdivisionSmoothing)
            if quads.vertexCount > 0 { quads.positions = surface.closestPoints(quads.positions).points }
            er.vertices = quads.vertexCount; er.faces = quads.faceCount
            er.quads = quads.faceCount; er.triangles = 0; er.polygons = 0
        }
        if let lines, options.guide.snap > 0, quads.vertexCount > 0 {
            _ = lines.snap(&quads.positions, tolerance: options.guide.snap * report.scale)
        }
        if let plane { Symmetry.symmetrize(&quads, plane: plane, tolerance: 0.25 * report.scale) }
        if let creaseLines {
            report.supportLoops = Self.supportLoops(&quads, creases: creaseLines, scale: report.scale, options: options.hardSurface,
                                                    surface: surface)
        }
        if !guides.isEmpty {
            let a = GuideField.alignment(quads, guides: guides, scale: report.scale)
            report.guideCoverage = a.coverage; report.guideDistance = a.distance
        }
        if let cg = report.creaseGuides {
            let a = GuideField.alignment(quads, guides: cg, scale: report.scale)
            report.creaseCoverage = a.coverage; report.creaseDistance = a.distance
        }
        report.extract = er
        report.seconds = Date().timeIntervalSince(t0)
        return (quads, report)
    }

    /// Support loops beside the creases (loop cuts), the new vertices put on the surface. Crease edges are those whose
    /// ends and midpoint lie within 2 % of a quad of a crease line (snapped vertices sit exactly on them).
    static func supportLoops(_ quads: inout PolyMesh, creases: GuideLines, scale: Float, options: HardSurfaceOptions,
                             surface: SurfaceIndex) -> SupportLoopReport {
        let before = quads.vertexCount
        let tol = 0.02 * scale
        let r = SupportLoops.insert(&quads, loops: options.supportLoops, width: options.supportWidth * scale,
                                    onCrease: { creases.nearest($0, radius: tol) != nil })
        if quads.vertexCount > before {
            let added = Array(quads.positions[(before * 3)...])
            let projected = surface.closestPoints(added).points
            quads.positions.replaceSubrange((before * 3)..., with: projected)
        }
        return r
    }

    /// Taubin smoothing (λ 0.5, μ −0.53, uniform weights) of a triangle mesh's positions; border vertices stay put.
    static func taubin(_ m: inout TriMesh, passes: Int) {
        let n = m.vertexCount
        guard passes > 0, n > 0 else { return }
        var keys = [UInt64]()
        keys.reserveCapacity(m.tris.count * 2)
        var border = [Bool](repeating: false, count: n)
        for c in 0..<m.tris.count where m.tris[c] >= 0 {
            let a = UInt64(UInt32(m.tris[Int(TriMesh.next(Int32(c)))])), b = UInt64(UInt32(m.tris[Int(TriMesh.prev(Int32(c)))]))
            keys.append(a << 32 | b); keys.append(b << 32 | a)
            if m.opposite[c] < 0 { border[Int(a)] = true; border[Int(b)] = true }
        }
        keys.sort()
        var start = [Int32](repeating: 0, count: n + 1), adj = [Int32]()
        adj.reserveCapacity(keys.count / 2)
        var prev = UInt64.max
        for k in keys where k != prev { prev = k; start[Int(k >> 32) + 1] += 1; adj.append(Int32(truncatingIfNeeded: k & 0xFFFF_FFFF)) }
        for v in 0..<n { start[v + 1] += start[v] }
        var next = m.positions
        for pass in 0..<(2 * passes) {
            let f: Float = pass % 2 == 0 ? 0.5 : -0.53
            for v in 0..<n where !border[v] && start[v + 1] > start[v] {
                var c = SIMD3<Float>()
                for k in Int(start[v])..<Int(start[v + 1]) {
                    let u = Int(adj[k])
                    c += SIMD3(m.positions[u * 3], m.positions[u * 3 + 1], m.positions[u * 3 + 2])
                }
                c /= Float(start[v + 1] - start[v])
                let p = SIMD3(m.positions[v * 3], m.positions[v * 3 + 1], m.positions[v * 3 + 2])
                let q = p + f * (c - p)
                next[v * 3] = q.x; next[v * 3 + 1] = q.y; next[v * 3 + 2] = q.z
            }
            swap(&m.positions, &next)
            next = m.positions
        }
    }

    /// Moves the dense half's open-border vertices within `tolerance` of the plane exactly onto it.
    static func snapBorder(_ mesh: inout TriMesh, plane: Symmetry.Plane, tolerance: Float) {
        let a = plane.axis.index
        for c in 0..<mesh.tris.count where mesh.tris[c] >= 0 && mesh.opposite[c] < 0 {
            // the edge opposite corner c is open: both its ends are border vertices
            for v in [Int(mesh.tris[Int(TriMesh.next(Int32(c)))]), Int(mesh.tris[Int(TriMesh.prev(Int32(c)))])]
            where abs(mesh.positions[v * 3 + a] - plane.offset) <= tolerance {
                mesh.positions[v * 3 + a] = plane.offset
            }
        }
    }
}
