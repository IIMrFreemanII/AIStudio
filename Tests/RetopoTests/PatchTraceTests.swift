import Foundation
import simd
import Testing
@testable import Retopo

@Suite("Patch trace")
struct PatchTraceTests {
    static func prepare(_ poly: PolyMesh, edge: Float?, triangles: Int? = nil)
        -> (TriMesh, [Float], OrientationField) {
        var tm = TriMesh(poly)
        if edge != nil || triangles != nil {
            var ro = ResampleOptions()
            if let e = edge { ro.targetEdgeLength = e }
            if let t = triangles { ro.targetVertices = t / 2 }
            tm = Resampler.isotropic(tm, options: ro).mesh
        }
        var o = FieldOptions(); o.useGPU = false; o.sharpAngle = 0
        let h = FieldHierarchy.build(tm, options: o)
        let (field, _) = OrientationField.solve(h, mesh: tm, options: o)
        return (tm, h.levels[0].normals, field)
    }

    static func roundedCube(_ p: PolyMesh) -> PolyMesh {
        var q = p
        for v in 0..<q.vertexCount {
            var s = SIMD3<Float>(q.positions[v * 3], q.positions[v * 3 + 1], q.positions[v * 3 + 2])
            s = normalize(s)
            for i in 0..<3 { s[i] = (s[i] < 0 ? -1 : 1) * pow(abs(s[i]), 0.4) }
            q.positions[v * 3] = s.x; q.positions[v * 3 + 1] = s.y; q.positions[v * 3 + 2] = s.z
        }
        return q
    }

    /// Structural checks every layout must satisfy.
    static func checkConsistency(_ m: TriMesh, _ l: PatchLayout) {
        #expect(l.triRegion.count == m.triangleSlots)
        #expect(!l.triRegion.contains(-1))
        #expect(l.regionValid.count == l.regionCount)
        #expect(l.regionSegStart.count == l.regionCount + 1)
        for r in 0..<l.regionCount {
            let range = l.regionRange(r)
            if l.regionValid[r] == 0 { #expect(range.isEmpty); continue }
            var sides = [Int]()
            for i in range {
                let s = Int(l.regionSeg[i])
                // the segment names the region
                #expect(l.segRegions[2 * s] == Int32(r) || l.segRegions[2 * s + 1] == Int32(r))
                // reversed flag matches left/right
                #expect((l.segRegions[2 * s] == Int32(r)) == (l.regionSegReversed[i] == 0))
                sides.append(Int(l.regionSegSide[i]))
            }
            // sides: 4 runs in order 0,1,2,3
            var runs = [Int]()
            for s in sides where runs.last != s { runs.append(s) }
            #expect(runs == [0, 1, 2, 3], "region \(r) sides \(sides)")
            // consecutive segments chain end to start
            for (a, i) in range.enumerated() {
                let j = range.lowerBound + (a + 1) % range.count
                let s = Int(l.regionSeg[i]), t = Int(l.regionSeg[j])
                let endNode = l.segNodes[2 * s + (l.regionSegReversed[i] == 0 ? 1 : 0)]
                let startNode = l.segNodes[2 * t + (l.regionSegReversed[j] == 0 ? 0 : 1)]
                #expect(endNode == startNode)
            }
        }
        for s in 0..<l.segmentCount {
            let seg = l.segment(s)
            #expect(seg.count >= 2)
            #expect(l.nodeVertex[Int(l.segNodes[2 * s])] == seg.first!)
            #expect(l.nodeVertex[Int(l.segNodes[2 * s + 1])] == seg.last!)
        }
    }

    static func dump(_ m: TriMesh, _ l: PatchLayout, _ f: OrientationField) {
        var sz = [Int](repeating: 0, count: l.regionCount)
        for x in l.triRegion { sz[Int(x)] += 1 }
        print("[patch] region sizes \(sz) valid \(l.regionValid)")
    }

    @Test func sphere() {
        let (m, n, f) = Self.prepare(Fixture.sphere(rings: 40, segments: 80), edge: 0.04)
        let sing = f.singularity.filter { $0 == 1 }.count, neg = f.singularity.filter { $0 == 3 }.count
        let (l, r) = PatchTracer.layout(m, normals: n, field: f)
        print("[patch] sphere tris \(m.triangleSlots) sing +\(sing) -\(neg) separatrices \(r.separatrices) unfinished \(r.unfinished) regions \(r.regions) valid \(r.validRegions) segments \(r.segments)")
        Self.dump(m, l, f)
        Self.checkConsistency(m, l)
        #expect(sing >= 2)
        #expect(r.regions >= 6)
        #expect(Double(r.validRegions) >= 0.8 * Double(r.regions))
    }

    @Test func roundedCubeShape() {
        let (m, n, f) = Self.prepare(Self.roundedCube(Fixture.sphere(rings: 40, segments: 80)), edge: 0.06)
        let sing = f.singularity.filter { $0 == 1 }.count, neg = f.singularity.filter { $0 == 3 }.count
        let (l, r) = PatchTracer.layout(m, normals: n, field: f)
        print("[patch] cube tris \(m.triangleSlots) sing +\(sing) -\(neg) separatrices \(r.separatrices) unfinished \(r.unfinished) regions \(r.regions) valid \(r.validRegions) segments \(r.segments)")
        Self.dump(m, l, f)
        Self.checkConsistency(m, l)
        #expect(r.regions >= 6)
        #expect(Double(r.validRegions) >= 0.8 * Double(r.regions))
    }

    @Test func torus() {
        let (m, n, f) = Self.prepare(Fixture.torus(major: 64, minor: 32), edge: nil)
        let (l, r) = PatchTracer.layout(m, normals: n, field: f)
        let sing = f.singularity.filter { $0 != 0 }.count
        print("[patch] torus tris \(m.triangleSlots) sing \(sing) separatrices \(r.separatrices) regions \(r.regions) valid \(r.validBeforeSplit)->\(r.validRegions) shells \(r.cutShells) annuli \(r.cutAnnuli) split \(r.splitRegions) merged \(r.mergedLeftovers)")
        Self.checkConsistency(m, l)
        #expect(r.regions >= 2)
        #expect(r.validRegions == r.regions)
    }

    @Test func deterministic() {
        let (m, n, f) = Self.prepare(Fixture.sphere(rings: 30, segments: 60), edge: 0.06)
        let a = PatchTracer.layout(m, normals: n, field: f).layout
        let b = PatchTracer.layout(m, normals: n, field: f).layout
        #expect(a == b)
    }

    @Test func timing100k() {
        let (m, n, f) = Self.prepare(Fixture.sphere(rings: 100, segments: 200), edge: nil, triangles: 100_000)
        let t0 = Date()
        let (l, r) = PatchTracer.layout(m, normals: n, field: f)
        let sing = f.singularity.filter { $0 != 0 }.count
        print("[perf] patch trace tris \(m.triangleSlots) sing \(sing) separatrices \(r.separatrices) regions \(r.regions) valid \(r.validRegions) trace \(Int(r.traceSeconds * 1000)) ms partition \(Int(r.partitionSeconds * 1000)) ms total \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        Self.checkConsistency(m, l)
        #expect(r.regions >= 1)
    }

    /// Opt-in: AISTUDIO_PATCH_OBJ = an OBJ file or a directory of *.obj; AISTUDIO_PATCH_TARGET = quads (default 1500).
    /// The dense mesh is built like the remesher's: edges = quad size / 4.
    @Test func objFromEnvironment() throws {
        guard let path = ProcessInfo.processInfo.environment["AISTUDIO_PATCH_OBJ"] else { return }
        let target = Double(ProcessInfo.processInfo.environment["AISTUDIO_PATCH_TARGET"] ?? "") ?? 1500
        var files = [URL(fileURLWithPath: path)]
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            files = try FileManager.default.contentsOfDirectory(atPath: path).filter { $0.hasSuffix(".obj") }.sorted()
                .map { URL(fileURLWithPath: path).appendingPathComponent($0) }
        }
        for url in files {
            let poly = try OBJ.read(url)
            var fo = FieldOptions(); fo.useGPU = false
            let base = MeshCleanup.clean(poly).mesh
            let area = Sampling.area(positions: base.positions, triangles: base.tris)
            let edgesPerQuad = Float(ProcessInfo.processInfo.environment["AISTUDIO_PATCH_EDGES"] ?? "") ?? 4
            let quad = Float((area / target).squareRoot())
            var ro = ResampleOptions(); ro.targetEdgeLength = quad / edgesPerQuad
            let m = Resampler.isotropic(base, options: ro).mesh
            let h = FieldHierarchy.build(m, options: fo)
            let (f, _) = OrientationField.solve(h, mesh: m, options: fo)
            var lo = LayoutOptions(); lo.quadSize = quad
            let t0 = Date()
            let (l, r) = PatchTracer.layout(m, normals: h.levels[0].normals, field: f, options: lo)
            let ms = Date().timeIntervalSince(t0) * 1000
            Self.checkConsistency(m, l)
            print(String(format: "[patch] %@ tris %d sing %d sep %d unfinished %d regions %d valid %d nonDisk %d corners %@ balanced %d medImb %.2f meanImb %.2f time %.0f ms",
                         url.lastPathComponent, m.triangleSlots, r.singularities, r.separatrices, r.unfinished,
                         r.regions, r.validRegions, r.nonDiskRegions, r.cornerHistogram.map(String.init).joined(separator: "/"),
                         r.balancedRegions, r.medianImbalance, r.meanImbalance, ms))
        }
    }

    /// Side lengths (sum of segment arc lengths) per valid region, as the remesher's dense mesh sees them.
    static func sideLengths(_ m: TriMesh, _ l: PatchLayout, region r: Int) -> [Float] {
        var len = [Float](repeating: 0, count: 4)
        for k in l.regionRange(r) {
            let seg = Array(l.segment(Int(l.regionSeg[k])))
            var s: Float = 0
            for i in 1..<seg.count { s += distance(m.position(seg[i - 1]), m.position(seg[i])) }
            len[Int(l.regionSegSide[k])] += s
        }
        return len
    }

    /// Valid regions whose opposite sides agree within 30 %.
    static func balancedCount(_ m: TriMesh, _ l: PatchLayout) -> Int {
        var n = 0
        for r in 0..<l.regionCount where l.regionValid[r] != 0 {
            let s = sideLengths(m, l, region: r)
            if abs(s[0] - s[2]) <= 0.3 * max(s[0], s[2]) && abs(s[1] - s[3]) <= 0.3 * max(s[1], s[3]) { n += 1 }
        }
        return n
    }

    /// Worst |a-c|/max(a,c) over sides 0/2 and 1/3 of all valid regions.
    static func worstOpposite(_ m: TriMesh, _ l: PatchLayout) -> Float {
        var worst: Float = 0
        for r in 0..<l.regionCount where l.regionValid[r] != 0 {
            let s = sideLengths(m, l, region: r)
            worst = max(worst, abs(s[0] - s[2]) / max(s[0], s[2]), abs(s[1] - s[3]) / max(s[1], s[3]))
        }
        return worst
    }

    static func remesherDense(_ poly: PolyMesh, edgesPerQuad: Float = 2) -> (TriMesh, [Float], OrientationField) {
        var fo = RemeshOptions().field
        fo.useGPU = false
        let base = MeshCleanup.clean(poly).mesh
        let area = Sampling.area(positions: base.positions, triangles: base.tris)
        var ro = ResampleOptions()
        ro.targetEdgeLength = Float((area / 1200).squareRoot()) / edgesPerQuad
        let dense = Resampler.isotropic(base, options: ro).mesh
        let h = FieldHierarchy.build(dense, options: fo)
        let (field, _) = OrientationField.solve(h, mesh: dense, options: fo)
        return (dense, h.levels[0].normals, field)
    }

    static func quadSize(_ poly: PolyMesh, faces: Double) -> Float {
        let base = MeshCleanup.clean(poly).mesh
        return Float((Sampling.area(positions: base.positions, triangles: base.tris) / faces).squareRoot())
    }

    @Test func cubeSidesAreBalanced() {
        var p = Fixture.sphere(rings: 48, segments: 72)
        for v in 0..<p.vertexCount {
            var q = normalize(SIMD3<Float>(p.positions[v * 3], p.positions[v * 3 + 1], p.positions[v * 3 + 2]))
            for k in 0..<3 { q[k] = (q[k] < 0 ? -1 : 1) * pow(abs(q[k]), 0.4) }
            p.positions[v * 3] = q.x; p.positions[v * 3 + 1] = q.y; p.positions[v * 3 + 2] = q.z
        }
        let (m, n, f) = Self.remesherDense(p)
        var lo = LayoutOptions(); lo.quadSize = Self.quadSize(p, faces: 1200)
        let (l, r) = PatchTracer.layout(m, normals: n, field: f, options: lo)
        print("[patch] remesher cube tris \(m.triangleSlots) sing \(r.singularities) sep \(r.separatrices) regions \(r.regions) valid \(r.validRegions)")
        for reg in 0..<l.regionCount where l.regionValid[reg] != 0 {
            var line = ""
            for k in l.regionRange(reg) {
                let sg = Int(l.regionSeg[k]); let seg = Array(l.segment(sg))
                var len: Float = 0
                for i in 1..<seg.count { len += distance(m.position(seg[i - 1]), m.position(seg[i])) }
                let o = l.segRegions[2 * sg] == Int32(reg) ? l.segRegions[2 * sg + 1] : l.segRegions[2 * sg]
                line += " [s\(l.regionSegSide[k]) n\(seg.count) \(String(format: "%.2f", len)) nb\(o)]"
            }
            print("[patch]   segs\(line)")
            print("[patch]   region \(reg) sides \(Self.sideLengths(m, l, region: reg).map { String(format: "%.2f", $0) })")
        }
        Self.checkConsistency(m, l)
        #expect(r.regions == 6)
        #expect(r.validRegions == 6)
        #expect(Self.worstOpposite(m, l) <= 0.4)   // pole positions come from the field; 0.34 seen, the neighbour structure is a cube
    }

    /// A sphere stretched x2.5 along y: every region must be a quad.
    @Test func capsuleAllValid() {
        var p = Fixture.sphere(rings: 48, segments: 72)
        for v in 0..<p.vertexCount { p.positions[v * 3 + 1] *= 2.5 }
        let (m, n, f) = Self.remesherDense(p)
        var lo = LayoutOptions(); lo.quadSize = Self.quadSize(p, faces: 1200)
        let (l, r) = PatchTracer.layout(m, normals: n, field: f, options: lo)
        print("[patch] capsule tris \(m.triangleSlots) sing \(r.singularities) sep \(r.separatrices) regions \(r.regions) valid \(r.validBeforeSplit)->\(r.validRegions) split \(r.splitRegions) annuli \(r.cutAnnuli) padded \(r.paddedCorners) dropped \(r.droppedCorners) corners \(r.cornerHistogram)")
        Self.checkConsistency(m, l)
        #expect(r.validRegions == r.regions)
    }
}
