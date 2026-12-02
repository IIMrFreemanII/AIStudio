import Foundation
import Retopo

/// Writes our own remesher's results into DIR/results/<method>/ so the normal scoring run compares them with the
/// baselines.
public enum RemeshBench {
    /// For each model (or `only`) and each target in bench.json: QuadRemesher.remesh → results/<method>/<model>-<target>.obj,
    /// times.json and remesh.json (the full reports).
    public static func run(dir: URL, only: Set<String>?, options: RemeshOptions = .init(), method: String = "ours",
                           targets: [Int]? = nil, log: (String) -> Void = { print($0) }) throws -> [String: RemeshReport] {
        let t0 = Date()
        let config = BenchConfig.load(dir)
        let out = dir.appendingPathComponent("results/\(method)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let timesURL = out.appendingPathComponent("times.json"), reportsURL = out.appendingPathComponent("remesh.json")
        var times = (try? JSONDecoder().decode([String: Double].self, from: Data(contentsOf: timesURL))) ?? [:]
        var reports = (try? JSONDecoder().decode([String: RemeshReport].self, from: Data(contentsOf: reportsURL))) ?? [:]
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            let source: PolyMesh
            do { source = try BenchSource.load(model.url) } catch { log("\(model.name): skipped, \(error)"); continue }
            for target in targets ?? config.targets {
                var o = options
                o.targetFaces = target
                let (mesh, r) = QuadRemesher.remesh(source, options: o)
                let key = "\(model.name)-\(target)"
                do { try OBJ.write(mesh, to: out.appendingPathComponent("\(key).obj")) } catch { log("\(key): write failed, \(error)"); continue }
                times[key] = r.seconds
                reports[key] = r
                let e = r.extract
                if o.symmetry != nil || o.autoSymmetry {
                    log(String(format: "%@ %d: symmetry %@ at %.4f, errors %@, seam %d vertices, %.2f s", model.name, target,
                               r.symmetry?.rawValue ?? "none", r.symmetryOffset,
                               r.symmetryErrors.map { String(format: "%.4f", $0) }.joined(separator: "/"), r.seamVertices, r.symmetrySeconds))
                }
                log(String(format: "%@ %@ %d: %d faces (%d quads, %d tris, %d polys), dense %d, calibration %.3f, poles field +%d/-%d, misfit %.3f, edges merge %d lattice %d ignored %d conflict %d refused %d, dropped %d, removed %d, filled %d, zipped %d, open %d, merged tris %d, traced %@ | clean %.2f s, rebuild %.2f s, resample %.2f s, field %.2f s, position %.2f s, extract %.2f s, total %.2f s",
                           model.name, method, target, e.faces, e.quads, e.triangles, e.polygons, r.denseVertices, r.calibration,
                           r.field.positiveSingularities, r.field.negativeSingularities, r.position.meanMisfit,
                           e.mergeEdges, e.latticeEdges, e.ignoredEdges, e.conflictEdges, e.refusedMerges, e.droppedLoops, e.removedFaces,
                           e.filledHoles, e.zippedFaces, e.openLoops, e.mergedTriangles, e.tracedSizes[3...].map(String.init).joined(separator: "/"), r.cleanupSeconds, r.rebuildSeconds, r.resampleSeconds,
                           r.field.hierarchySeconds + r.field.solveSeconds, r.position.seconds, e.seconds, r.seconds))
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(times).write(to: timesURL, options: .atomic)
        try enc.encode(reports).write(to: reportsURL, options: .atomic)
        log(String(format: "[perf] remesh: %d results in %.2f s", reports.count, Date().timeIntervalSince(t0)))
        return reports
    }
}
