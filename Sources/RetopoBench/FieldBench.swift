import Foundation
import Retopo

/// One model at one target: the orientation field solve, plus optional CPU and plain-smoothing reruns.
public struct FieldRow: Codable, Sendable, Equatable {
    public var model: String
    public var target: Int
    public var report: FieldReport          // the run with the GPU setting asked for
    public var cpuSeconds: Double?          // solveSeconds of a CPU-only rerun when --field-compare, else nil
    public var cpuPositive: Int?, cpuNegative: Int?
    public var plainPositive: Int?, plainNegative: Int?   // curvatureWeight 0 (plain Instant Meshes smoothing) when --field-compare

    public init(model: String, target: Int, report: FieldReport, cpuSeconds: Double? = nil,
                cpuPositive: Int? = nil, cpuNegative: Int? = nil, plainPositive: Int? = nil, plainNegative: Int? = nil) {
        self.model = model; self.target = target; self.report = report; self.cpuSeconds = cpuSeconds
        self.cpuPositive = cpuPositive; self.cpuNegative = cpuNegative
        self.plainPositive = plainPositive; self.plainNegative = plainNegative
    }
}

public enum FieldBench {
    /// For each model (or `only`) and target: read DIR/prep/<model>-<target>.obj (from --prep), solve the direction field,
    /// write DIR/field/<model>-<target>.dirs.f32 (xyz Float32 per vertex) and .sing.i8 (Int8 per triangle), and
    /// DIR/report/field.json + field.md. With `compare`, also reruns on the CPU and with curvatureWeight 0.
    public static func run(dir: URL, targets: [Int], only: Set<String>?, options: FieldOptions, compare: Bool,
                           log: (String) -> Void = { print($0) }) throws -> [FieldRow] {
        let t0 = Date()
        let fm = FileManager.default
        let prepDir = dir.appendingPathComponent("prep"), fieldDir = dir.appendingPathComponent("field")
        let report = dir.appendingPathComponent("report")
        try fm.createDirectory(at: fieldDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: report, withIntermediateDirectories: true)
        var rows = [FieldRow]()
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            for target in targets {
                let name = "\(model.name)-\(target)"
                let objURL = prepDir.appendingPathComponent("\(name).obj")
                guard fm.fileExists(atPath: objURL.path) else {
                    log("\(model.name) \(target): no prep mesh, run --prep first")
                    continue
                }
                do {
                    var mesh = TriMesh(try OBJ.read(objURL))
                    if mesh.liveTriangleCount != mesh.triangleSlots || mesh.vertexCorner.contains(-1) {
                        log("\(model.name) \(target): warning, prep mesh is not compact; solving the compacted mesh and writing it to field/\(name).obj")
                        mesh = mesh.compacted()
                        try OBJ.write(mesh.toPolyMesh(), to: fieldDir.appendingPathComponent("\(name).obj"))
                    }
                    let (field, r) = OrientationField.solve(mesh, options: options)
                    field.directions.withUnsafeBufferPointer {
                        try? Data(buffer: $0).write(to: fieldDir.appendingPathComponent("\(name).dirs.f32"), options: .atomic)
                    }
                    field.singularity.withUnsafeBufferPointer {
                        try? Data(buffer: $0).write(to: fieldDir.appendingPathComponent("\(name).sing.i8"), options: .atomic)
                    }
                    var row = FieldRow(model: model.name, target: target, report: r)
                    var extra = ""
                    if compare {
                        var cpu = options; cpu.useGPU = false
                        let cr = OrientationField.solve(mesh, options: cpu).report
                        var plain = options; plain.curvatureWeight = 0
                        let pr = OrientationField.solve(mesh, options: plain).report
                        row.cpuSeconds = cr.solveSeconds
                        row.cpuPositive = cr.positiveSingularities; row.cpuNegative = cr.negativeSingularities
                        row.plainPositive = pr.positiveSingularities; row.plainNegative = pr.negativeSingularities
                        extra = String(format: " | cpu solve %.3f s, poles +%d/-%d | plain +%d/-%d", cr.solveSeconds,
                                       cr.positiveSingularities, cr.negativeSingularities,
                                       pr.positiveSingularities, pr.negativeSingularities)
                    }
                    rows.append(row)
                    log(String(format: "%@ field %d: %d verts, %d levels, %d colours, features %d (%d verts, off by %.1f°), boundary %d, constrained %d, guided %d, poles +%d/-%d, mean angle %.2f°, hierarchy %.3f s, solve %.3f s, gpu %@",
                               model.name, target, r.vertices, r.levels, r.colors, r.featureEdges, r.featureVertices, r.featureDeviation, r.boundaryEdges,
                               r.constrainedVertices, r.guidedVertices, r.positiveSingularities, r.negativeSingularities,
                               r.meanEdgeAngle, r.hierarchySeconds, r.solveSeconds, r.gpu ? "yes" : "no") + extra)
                } catch {
                    log("\(model.name) \(target): skipped, \(error)")
                }
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rows).write(to: report.appendingPathComponent("field.json"), options: .atomic)
        try markdown(rows).write(to: report.appendingPathComponent("field.md"), atomically: true, encoding: .utf8)
        log(String(format: "[perf] field: %d results in %.2f s", rows.count, Date().timeIntervalSince(t0)))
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

    public static func markdown(_ rows: [FieldRow]) -> String {
        var out = "# Retopology direction field\n\n"
        out += "\(ISO8601DateFormatter().string(from: Date()).prefix(10)) · \(Set(rows.map(\.model)).count) models\n\n"
        let compare = rows.contains { $0.cpuSeconds != nil }
        var headers = ["verts", "levels", "colours", "feature edges", "feature verts", "feature off °", "boundary edges", "constrained", "guided",
                       "poles +", "poles −", "poles", "mean angle °", "hierarchy s", "solve s", "gpu"]
        if compare { headers += ["cpu solve s", "cpu poles", "plain poles"] }
        out += table(
            headers: headers,
            rows: rows.map { r in
                let s = r.report
                var cells: [Double] = [Double(s.vertices), Double(s.levels), Double(s.colors), Double(s.featureEdges),
                                       Double(s.featureVertices), Double(s.featureDeviation), Double(s.boundaryEdges), Double(s.constrainedVertices), Double(s.guidedVertices),
                                       Double(s.positiveSingularities), Double(s.negativeSingularities),
                                       Double(s.positiveSingularities + s.negativeSingularities), Double(s.meanEdgeAngle),
                                       s.hierarchySeconds, s.solveSeconds, s.gpu ? 1 : 0]
                if compare {
                    cells += [r.cpuSeconds ?? 0, Double((r.cpuPositive ?? 0) + (r.cpuNegative ?? 0)),
                              Double((r.plainPositive ?? 0) + (r.plainNegative ?? 0))]
                }
                return cells
            },
            labels: rows.map { [$0.model, String($0.target)] }, intColumns: Set(0...4).union(6...11).union([17, 18]), labelHeaders: ["model", "target"],
            yesNoColumns: [15])
        return out
    }
}
