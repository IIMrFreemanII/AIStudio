import Foundation
import simd
import Testing
@testable import Retopo

/// End-to-end: clean → dense resample → direction field → position field → extraction (pure quads by default).
@Suite("Quad remesher")
struct QuadRemesherTests {
    struct Shape { var faces = 0, quads = 0, boundaryEdges = 0, poles = 0, interior = 0 }

    static func shape(_ m: PolyMesh) -> Shape {
        var s = Shape()
        s.faces = m.faceCount
        var keys = [UInt64]()
        for f in 0..<m.faceCount {
            let st = Int(m.faceStart[f]), k = m.faceSize(f)
            if k == 4 { s.quads += 1 }
            for i in 0..<k {
                let a = UInt32(m.faceVerts[st + i]), b = UInt32(m.faceVerts[st + (i + 1) % k])
                keys.append(UInt64(min(a, b)) << 32 | UInt64(max(a, b)))
            }
        }
        keys.sort()
        var valence = [Int](repeating: 0, count: m.vertexCount), boundary = [Bool](repeating: false, count: m.vertexCount)
        var i = 0
        while i < keys.count {
            var j = i + 1
            while j < keys.count && keys[j] == keys[i] { j += 1 }
            let a = Int(keys[i] >> 32), b = Int(keys[i] & 0xffff_ffff)
            valence[a] += 1; valence[b] += 1
            if j - i == 1 { s.boundaryEdges += 1; boundary[a] = true; boundary[b] = true }
            i = j
        }
        for v in 0..<m.vertexCount where valence[v] > 0 && !boundary[v] {
            s.interior += 1
            if valence[v] != 4 { s.poles += 1 }
        }
        return s
    }

    static func run(_ poly: PolyMesh, target: Int, name: String,
                    configure: (inout RemeshOptions) -> Void = { _ in }) -> (Shape, RemeshReport) {
        var o = RemeshOptions()
        o.targetFaces = target
        o.field.useGPU = false
        configure(&o)
        let (m, r) = QuadRemesher.remesh(poly, options: o)
        let s = shape(m)
        print("[info] remesh \(name): \(s.faces) faces (target \(target)), quads \(s.quads), holes \(s.boundaryEdges), poles \(s.poles)/\(s.interior), dense \(r.denseVertices), calibration \(r.calibration), \(String(format: "%.2f", r.seconds)) s")
        return (s, r)
    }

    @Test func sphere() {
        let (s, _) = Self.run(Fixture.sphere(rings: 48, segments: 96), target: 600, name: "sphere")
        #expect(s.quads == s.faces)
        #expect(s.boundaryEdges == 0)
        #expect(abs(Double(s.faces) / 600 - 1) < 0.1)
        #expect(Double(s.poles) / Double(s.interior) < 0.1)
    }

    @Test func torus() {
        let (s, _) = Self.run(Fixture.torus(major: 96, minor: 48), target: 800, name: "torus")
        #expect(s.quads == s.faces)
        #expect(s.boundaryEdges == 0)
        #expect(abs(Double(s.faces) / 800 - 1) < 0.1)
        // Equal-sized quads can't wrap a torus without poles: the inner ring (2π·0.7) holds fewer quads than the
        // outer one (2π·1.3), so rows must end somewhere (measured 10 %). A pole-free torus needs stretched quads.
        #expect(Double(s.poles) / Double(s.interior) < 0.15)
    }

    @Test func box() {
        let (s, _) = Self.run(Fixture.triCube(24), target: 600, name: "box")
        #expect(s.quads == s.faces)
        #expect(s.boundaryEdges == 0)
        #expect(abs(Double(s.faces) / 600 - 1) < 0.1)
    }

    /// Hard surface on a cube: the 12 edges come back as crease guides and quad edges run along them, closed and pure.
    @Test func hardSurfaceFollowsCubeEdges() {
        let (s, r) = Self.run(Fixture.triCube(24), target: 600, name: "hard cube") { $0.hardSurface.enabled = true }
        print(String(format: "[info] hard cube: creases %d curves (%d used), coverage %.2f, distance %.3f",
                     r.creases?.curves ?? 0, r.creaseGuides?.count ?? 0, r.creaseCoverage, r.creaseDistance))
        #expect(r.creases?.curves == 12)
        #expect(r.creaseCoverage > 0.9)
        #expect(s.quads == s.faces)
        #expect(s.boundaryEdges == 0)
    }

    /// A slab thinner than half a quad: its rims leave slits one lattice cell wide (overlapping faces there are dropped),
    /// which the zipper closes.
    @Test func thinSlab() {
        var p = Fixture.triCube(24)
        for v in 0..<p.vertexCount { p.positions[v * 3 + 1] *= 0.03; p.positions[v * 3 + 2] *= 0.6 }
        let (s, r) = Self.run(p, target: 400, name: "thin slab")
        let (off, _) = Self.run(p, target: 400, name: "thin slab, no zip") { $0.extract.zipChord = 0 }
        print("[info] thin slab: thickness / quad \(String(format: "%.2f", 0.06 / r.scale)), holes \(s.boundaryEdges) (no zip \(off.boundaryEdges))")
        #expect(0.06 / r.scale < 0.7)
        #expect(s.quads == s.faces)
        #expect(s.boundaryEdges == 0)
        #expect(off.boundaryEdges > s.boundaryEdges)
    }
}
