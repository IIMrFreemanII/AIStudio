import Foundation
import Retopo
import RetopoIO

/// Writes our own remesher's results into DIR/results/<method>/ so the normal scoring run compares them with the
/// baselines.
public enum RemeshBench {
    /// For each model (or `only`) and each target in bench.json: QuadRemesher.remesh → results/<method>/<model>-<target>.obj,
    /// times.json and remesh.json (the full reports).
    public static func run(dir: URL, only: Set<String>?, options: RemeshOptions = .init(), method: String = "ours",
                           targets: [Int]? = nil, loops: Bool = false, faceDetail: Float = 1,
                           log: (String) -> Void = { print($0) }) throws -> [String: RemeshReport] {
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
            // character loops: found once per model (cached beside the results), then used at every target
            var guides = options.guides
            var paint = options.density.paint
            if loops {
                let cache = out.appendingPathComponent("\(model.name).loops.json")
                let faceCache = out.appendingPathComponent("\(model.name).face.json")
                if let data = try? Data(contentsOf: cache), let g = try? JSONDecoder().decode(GuideCurves.self, from: data) {
                    guides.append(contentsOf: g)
                    if faceDetail > 1, let fd = try? Data(contentsOf: faceCache), let f = try? JSONDecoder().decode([Float].self, from: fd), f.count == 4 {
                        paint.append(SIMD3(f[0], f[1], f[2]), radius: f[3], factor: faceDetail)
                    }
                } else {
                    var lo = LoopOptions()
                    lo.debugDirectory = out.appendingPathComponent("loops-\(model.name)")
                    let found = try CharacterLoops.find(model: model.url, options: lo)
                    log(String(format: "%@: loops %@ (face %@, body %@, %d views, %.2f s)", model.name,
                               found.guides.labels.joined(separator: ","), found.faceFound ? "yes" : "no",
                               found.bodyFound ? "yes" : "no", found.views, found.seconds))
                    try JSONEncoder().encode(found.guides).write(to: cache, options: .atomic)
                    guides.append(contentsOf: found.guides)
                    if let st = RetopoJob.faceStamp(found) {
                        try JSONEncoder().encode([st.centre.x, st.centre.y, st.centre.z, st.radius]).write(to: faceCache, options: .atomic)
                        if faceDetail > 1 { paint.append(st.centre, radius: st.radius, factor: faceDetail) }
                    }
                }
            }
            for target in targets ?? config.targets {
                var o = options
                o.targetFaces = target
                o.guides = guides
                o.density.paint = paint
                let (mesh, r) = QuadRemesher.remesh(source, options: o)
                let key = "\(model.name)-\(target)"
                do { try OBJ.write(mesh, to: out.appendingPathComponent("\(key).obj")) } catch { log("\(key): write failed, \(error)"); continue }
                times[key] = r.seconds
                reports[key] = r
                let e = r.extract
                if let p = r.patches {
                    let l = p.layout
                    log(String(format: "%@ %d: patches %@ — singularities %d, separatrices %d (unfinished %d), regions %d (valid %d), segments %d, steps %d, stretch worst %.1f mean %.2f, collapsed %d, trace %.2f s, partition %.2f s, total %.2f s",
                               model.name, target, p.failure ?? "used", l.singularities, l.separatrices, l.unfinished,
                               l.regions, l.validRegions, l.segments, p.quantizeSteps, p.worstStretch, p.meanStretch,
                               p.collapsedRegions, l.traceSeconds, l.partitionSeconds, p.seconds))
                }
                if let d = r.density {
                    log(String(format: "%@ %d: density sizes %.2f…%.2f, thin %d, painted %d, %.3f s", model.name, target,
                               d.minSize, d.maxSize, d.thinVertices, d.paintedVertices, d.seconds))
                }
                if let c = r.creases {
                    // crease coverage, against the plain results/ours remesh when there is one
                    let plain = try? OBJ.read(dir.appendingPathComponent("results/ours/\(key).obj"))
                    let b = r.creaseGuides.flatMap { g in plain.map { GuideField.alignment($0, guides: g, scale: r.scale).coverage } }
                    log(String(format: "%@ %d: creases %d edges (kept %d), %d curves (%d closed, %d corners), %.2f long, used %d; coverage %.3f%@, distance %.3f, %.3f s",
                               model.name, target, c.sharpEdges, c.keptEdges, c.curves, c.closedCurves, c.corners, c.length,
                               r.creaseGuides?.count ?? 0, r.creaseCoverage, b.map { String(format: " (plain %.3f)", $0) } ?? "",
                               r.creaseDistance, c.seconds))
                }
                if let sl = r.supportLoops {
                    log(String(format: "%@ %d: support loops on %d crease edges (%d box corners): %d new vertices, %d grid / %d corner / %d fan faces, %.3f s",
                               model.name, target, sl.creaseEdges, sl.cornerVertices, sl.newVertices, sl.gridFaces, sl.cornerFaces, sl.fanFaces, sl.seconds))
                }
                if !o.guides.isEmpty {
                    // per loop kind (label prefix), ours with guides vs the plain results/ours remesh if there is one
                    let plainURL = dir.appendingPathComponent("results/ours/\(key).obj")
                    let plain = try? OBJ.read(plainURL)
                    var kinds = [String]()
                    for l in o.guides.labels {
                        let k = l.isEmpty ? "drawn" : String(l.prefix { $0 != "." })
                        if !kinds.contains(k) { kinds.append(k) }
                    }
                    var parts = [String]()
                    for k in kinds {
                        var g = o.guides
                        g.filter { ($0.isEmpty ? "drawn" : String($0.prefix { $0 != "." })) == k }
                        let a = GuideField.alignment(mesh, guides: g, scale: r.scale)
                        let b = plain.map { GuideField.alignment($0, guides: g, scale: r.scale).coverage }
                        parts.append(String(format: "%@ %.2f", k, a.coverage) + (b.map { String(format: " (plain %.2f)", $0) } ?? ""))
                    }
                    let all = plain.map { GuideField.alignment($0, guides: o.guides, scale: r.scale).coverage }
                    log("\(model.name) \(target): coverage by kind: " + parts.joined(separator: ", ")
                        + (all.map { String(format: "; plain overall %.3f", $0) } ?? ""))
                    log(String(format: "%@ %d: guides %d (skipped %d), guided vertices %d, line vertices %d, coverage %.3f, distance %.3f",
                               model.name, target, r.guideCurves, r.guidesSkipped, r.guidedVertices, r.position.lineVertices,
                               r.guideCoverage, r.guideDistance))
                }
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
