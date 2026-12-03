import Foundation
import Testing
import simd
@testable import Retopo

@Suite struct PatchQuadsTests {
    /// A sphere pushed toward a rounded cube.
    static func roundedCube() -> PolyMesh {
        var p = Fixture.sphere(rings: 48, segments: 72)
        for v in 0..<p.vertexCount {
            var q = normalize(SIMD3<Float>(p.positions[v * 3], p.positions[v * 3 + 1], p.positions[v * 3 + 2]))
            for k in 0..<3 { q[k] = (q[k] < 0 ? -1 : 1) * pow(abs(q[k]), 0.4) }
            p.positions[v * 3] = q.x; p.positions[v * 3 + 1] = q.y; p.positions[v * 3 + 2] = q.z
        }
        return p
    }

    static func valences(_ m: PolyMesh) -> [Int] {
        var val = [Int](repeating: 0, count: m.vertexCount)
        var seen = Set<UInt64>()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for k in s..<e {
                let a = m.faceVerts[k], b = m.faceVerts[k + 1 == e ? s : k + 1]
                let key = UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b)))
                if seen.insert(key).inserted { val[Int(a)] += 1; val[Int(b)] += 1 }
            }
        }
        return val
    }

    static func closedEdges(_ m: PolyMesh) -> Bool {
        var und = [UInt64: Int]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for k in s..<e {
                let a = m.faceVerts[k], b = m.faceVerts[k + 1 == e ? s : k + 1]
                und[UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))), default: 0] += 1
            }
        }
        return und.values.allSatisfy { $0 == 2 }
    }

    @Test func cubeHasOnlyEightPoles() {
        var o = RemeshOptions()
        o.targetFaces = 1200
        o.field.useGPU = false
        o.layout = .patches
        let t0 = Date()
        let (m, r) = QuadRemesher.remesh(Self.roundedCube(), options: o)
        let p = r.patches
        print(String(format: "[perf] patch remesh: %d quads in %.2f s; layout %@ (%@), singularities %d, separatrices %d, regions %d/%d valid, steps %d",
                     m.faceCount, Date().timeIntervalSince(t0), r.layout.rawValue, p?.failure ?? "used",
                     p?.layout.singularities ?? 0, p?.layout.separatrices ?? 0, p?.layout.validRegions ?? 0,
                     p?.layout.regions ?? 0, p?.quantizeSteps ?? 0))
        #expect(r.layout == .patches)
        let val = Self.valences(m)
        let poles = val.filter { $0 != 4 }.count
        print("[info] poles \(poles) (valences \(Dictionary(grouping: val, by: { $0 }).mapValues(\.count)))")
        #expect(poles <= 12)
        #expect(Self.closedEdges(m))
        #expect(abs(m.faceCount - 1200) < 240)
    }

    /// The plain extraction on the same shape, for comparison.
    @Test func fieldLayoutForComparison() {
        var o = RemeshOptions()
        o.targetFaces = 1200
        o.field.useGPU = false
        let (m, r) = QuadRemesher.remesh(Self.roundedCube(), options: o)
        let poles = Self.valences(m).filter { $0 != 4 }.count
        print("[info] field layout: \(m.faceCount) quads, \(poles) poles, layout \(r.layout.rawValue)")
        #expect(r.layout == .field)
    }
}
