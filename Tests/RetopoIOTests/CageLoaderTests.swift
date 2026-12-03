import Foundation
import Retopo
import Testing
@testable import RetopoIO

@Suite struct CageLoaderTests {
    @Test func loadsRemeshedGLBAsQuadCage() throws {
        let src = try RetopoJobTests.sphereGLB()
        let dir = src.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = RetopoSettings(targetQuads: 600, textureSize: 256)
        let r = try RetopoJob.run(source: src, settings: settings)
        let out = dir.appendingPathComponent("remeshed.glb")
        try r.glb.write(to: out)

        let cage = try #require(try CageLoader.load(out))
        #expect(cage.faceCount == r.quads)
        for f in 0..<cage.faceCount { #expect(cage.faceSize(f) == 4) }
        #expect(EdgeTable(cage).boundaryEdges == 0)
        #expect(cage.faceVerts.allSatisfy { $0 >= 0 && Int($0) < cage.vertexCount })

        let again = try RetopoJob.finish(low: cage, source: src, settings: settings)
        #expect(again.quads == cage.faceCount)
        #expect(again.triangles == 2 * cage.faceCount)

        // a mixed cage (one quad split into two triangles) still finishes, as fan triangles
        var mixed = cage
        let s = Int(mixed.faceStart[0])
        let q = Array(mixed.faceVerts[s..<s + 4])
        var m2 = PolyMesh(positions: cage.positions)
        m2.appendFace([q[0], q[1], q[2]]); m2.appendFace([q[0], q[2], q[3]])
        for f in 1..<cage.faceCount { m2.appendFace(Array(cage.faceVerts[Int(cage.faceStart[f])..<Int(cage.faceStart[f + 1])])) }
        mixed = m2
        let mixedResult = try RetopoJob.finish(low: mixed, source: src, settings: settings)
        #expect(mixedResult.triangles == 2 * cage.faceCount)

        #expect(throws: RetopoIO.RetopoError.self) { try RetopoJob.finish(low: PolyMesh(), source: src, settings: settings) }
    }

    @Test func unreadableFileGivesNil() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nothing-\(UUID().uuidString).glb")
        #expect(try CageLoader.load(url) == nil)
    }
}
