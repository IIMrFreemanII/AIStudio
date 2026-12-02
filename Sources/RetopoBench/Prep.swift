import Foundation
import Retopo

/// One model at one target: its cleanup, the resample and the error of the result against the source.
public struct PrepRow: Codable, Sendable, Equatable {
    public var model: String
    public var cleanup: CleanupReport
    public var target: Int                      // target vertices
    public var resample: ResampleReport
    public var meanError: Double, worstError: Double   // percent of the diagonal
    public var genus: Int                       // of the cleaned mesh, before any rebuild
    public var rebuilt: Bool
    public var rebuild: RebuildReport?

    public init(model: String, cleanup: CleanupReport, target: Int, resample: ResampleReport,
                meanError: Double, worstError: Double, genus: Int = 0, rebuilt: Bool = false, rebuild: RebuildReport? = nil) {
        self.model = model; self.cleanup = cleanup; self.target = target; self.resample = resample
        self.meanError = meanError; self.worstError = worstError
        self.genus = genus; self.rebuilt = rebuilt; self.rebuild = rebuild
    }
}

public enum RebuildMode: String, Sendable {
    case auto, always, never
}

public enum Prep {
    /// For each model in DIR/models (or `only`): load, clean, rebuild the surface when `rebuild` says so, then resample at
    /// each target (reference = the rebuilt mesh if there is one, else the cleaned mesh). Writes
    /// DIR/prep/<model>-<target>.obj, <model>-rebuilt.obj and DIR/report/prep.json + prep.md.
    public static func run(dir: URL, targets: [Int], only: Set<String>?, rebuild: RebuildMode = .auto,
                           rebuildResolution: Int = 128, closeRadius: Float = 3, openRadius: Float = 1,
                           log: (String) -> Void = { print($0) }) throws -> [PrepRow] {
        let t0 = Date()
        let fm = FileManager.default
        let prepDir = dir.appendingPathComponent("prep"), report = dir.appendingPathComponent("report")
        try fm.createDirectory(at: prepDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: report, withIntermediateDirectories: true)
        var rows = [PrepRow]()
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            do {
                let source = try BenchSource.load(model.url)
                let sourceIndex = SurfaceIndex(positions: source.positions, triangles: source.triangulated())
                let (clean, cr) = MeshCleanup.clean(source)
                log(String(format: "%@ cleanup: %d → %d tris, welded %d, degenerate %d, duplicate %d, non-manifold %d, flipped %d, split %d, fins %d, removed components %d, loops %d, %.2f s",
                           model.name, cr.inputTriangles, cr.outputTriangles, cr.weldedVertices, cr.degenerateTriangles,
                           cr.duplicateTriangles, cr.nonManifoldEdges, cr.flippedTriangles, cr.splitVertices,
                           cr.removedNonManifoldTriangles, cr.removedComponents, cr.boundaryLoops, cr.seconds))
                let genus = SurfaceRebuild.genus(clean)
                var base = clean
                var rebuildReport: RebuildReport?
                let doRebuild = rebuild == .always || (rebuild == .auto && SurfaceRebuild.needed(clean, cleanup: cr))
                if doRebuild {
                    var ro = RebuildOptions()
                    ro.resolution = rebuildResolution
                    ro.closeRadius = closeRadius; ro.openRadius = openRadius
                    let (rebuilt, rp) = SurfaceRebuild.rebuild(clean, options: ro)
                    base = rebuilt
                    rebuildReport = rp
                    try OBJ.write(rebuilt.toPolyMesh(), to: prepDir.appendingPathComponent("\(model.name)-rebuilt.obj"))
                    log(String(format: "%@ rebuild @%d close %.1f open %.1f: genus %d → %d, loops %d → %d, components %d, %d verts, %d tris, solid changed %d, snapped %d (reverted %d), smoothed %d, coarse %d, fine %d, %.2f s",
                               model.name, rp.resolution, rp.closeRadius, rp.openRadius, rp.genusBefore, rp.genusAfter, rp.boundaryLoopsBefore, rp.boundaryLoopsAfter,
                               rp.componentsAfter, rp.outputVertices, rp.outputTriangles, rp.solidChanged, rp.snapped, rp.snapReverted, rp.smoothed,
                               rp.coarsePoints, rp.finePoints, rp.seconds))
                }
                let c = base.compacted()
                let reference = SurfaceIndex(positions: c.positions, triangles: c.tris)
                for target in targets {
                    var o = ResampleOptions()
                    o.targetVertices = target
                    let (out, rr) = Resampler.isotropic(base, reference: reference, options: o)
                    let poly = out.toPolyMesh()
                    try OBJ.write(poly, to: prepDir.appendingPathComponent("\(model.name)-\(target).obj"))
                    let score = Metrics.score(poly, source: source, sourceIndex: sourceIndex)
                    rows.append(PrepRow(model: model.name, cleanup: cr, target: target, resample: rr,
                                        meanError: score.meanError, worstError: score.worstError,
                                        genus: genus, rebuilt: doRebuild, rebuild: rebuildReport))
                    log(String(format: "%@ resample %d: %d verts, %d tris, CV %.3f, min angle p1 %.1f°, regular %.1f%%, mean %.3f%%, worst %.3f%%, splits %d, collapses %d, flips %d, %.2f s",
                               model.name, target, rr.outputVertices, rr.outputTriangles, rr.edgeLengthCV, rr.minAngleP1,
                               rr.regularShare, score.meanError, score.worstError, rr.splits, rr.collapses, rr.flips, rr.seconds))
                }
            } catch {
                log("\(model.name): skipped, \(error)")
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rows).write(to: report.appendingPathComponent("prep.json"), options: .atomic)
        try markdown(rows).write(to: report.appendingPathComponent("prep.md"), atomically: true, encoding: .utf8)
        log(String(format: "[perf] prep: %d results in %.2f s", rows.count, Date().timeIntervalSince(t0)))
        return rows
    }

    // MARK: report

    private static func table(headers: [String], rows: [[Double]], labels: [[String]], intColumns: Set<Int>, labelHeaders: [String],
                              yesNoColumns: Set<Int> = []) -> String {
        var out = "| \(labelHeaders.joined(separator: " | ")) | \(headers.joined(separator: " | ")) |\n"
        out += "|" + String(repeating: "---|", count: labelHeaders.count) + String(repeating: "---:|", count: headers.count) + "\n"
        func fmt(_ v: Double, _ i: Int, mean: Bool) -> String {
            if yesNoColumns.contains(i) { return mean ? "" : (v != 0 ? "yes" : "no") }
            return intColumns.contains(i) ? (mean ? String(format: "%.0f", v) : String(Int(v))) : String(format: "%.2f", v)
        }
        for (r, cells) in rows.enumerated() {
            out += "| \(labels[r].joined(separator: " | ")) | " + cells.enumerated().map { fmt($1, $0, mean: false) }.joined(separator: " | ") + " |\n"
        }
        if !rows.isEmpty {
            var mean = [Double](repeating: 0, count: headers.count)
            for cells in rows { for (i, v) in cells.enumerated() { mean[i] += v / Double(rows.count) } }
            let blanks = [String](repeating: "", count: labelHeaders.count - 1)
            out += "| **mean** | " + (blanks.isEmpty ? "" : blanks.joined(separator: " | ") + " | ")
                + mean.enumerated().map { fmt($1, $0, mean: true) }.joined(separator: " | ") + " |\n"
        }
        return out
    }

    public static func markdown(_ rows: [PrepRow]) -> String {
        var out = "# Retopology prep: cleanup and isotropic resampling\n\n"
        out += "\(ISO8601DateFormatter().string(from: Date()).prefix(10)) · \(Set(rows.map(\.model)).count) models\n\n## Cleanup\n\n"
        var seen = Set<String>(), first = [PrepRow]()
        for r in rows where seen.insert(r.model).inserted { first.append(r) }
        out += table(
            headers: ["input tris", "welded", "degenerate", "duplicate", "non-manifold edges", "flipped", "split vertices",
                      "removed fins", "removed components", "boundary loops", "output tris", "seconds",
                      "genus", "rebuilt", "genus after", "loops after", "rebuild s", "solid changed"],
            rows: first.map { r in
                let c = r.cleanup
                return [Double(c.inputTriangles), Double(c.weldedVertices), Double(c.degenerateTriangles), Double(c.duplicateTriangles),
                        Double(c.nonManifoldEdges), Double(c.flippedTriangles), Double(c.splitVertices),
                        Double(c.removedNonManifoldTriangles), Double(c.removedComponents), Double(c.boundaryLoops),
                        Double(c.outputTriangles), c.seconds,
                        Double(r.genus), r.rebuilt ? 1 : 0, Double(r.rebuild?.genusAfter ?? r.genus),
                        Double(r.rebuild?.boundaryLoopsAfter ?? c.boundaryLoops), r.rebuild?.seconds ?? 0,
                        Double(r.rebuild?.solidChanged ?? 0)]
            },
            labels: first.map { [$0.model] }, intColumns: Set(0...10).union([12, 14, 15, 17]), labelHeaders: ["model"],
            yesNoColumns: [13])
        out += "\n## Resample\n\n"
        out += table(
            headers: ["output verts", "output tris", "edge CV", "min angle p1", "regular %", "mean err %", "worst err %", "seconds"],
            rows: rows.map { r in
                let s = r.resample
                return [Double(s.outputVertices), Double(s.outputTriangles), Double(s.edgeLengthCV), Double(s.minAngleP1),
                        Double(s.regularShare), r.meanError, r.worstError, s.seconds]
            },
            labels: rows.map { [$0.model, String($0.target)] }, intColumns: Set([0, 1]), labelHeaders: ["model", "target"])
        return out
    }
}
