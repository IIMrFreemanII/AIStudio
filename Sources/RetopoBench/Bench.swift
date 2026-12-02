import Foundation
import Retopo

/// One scored result.
public struct BenchRow: Codable, Sendable, Equatable {
    public var model: String
    public var method: String
    public var target: Int
    public var score: RetopoScore

    public init(model: String, method: String, target: Int, score: RetopoScore) {
        self.model = model; self.method = method; self.target = target; self.score = score
    }
}

public enum Bench {
    /// Scores every result under DIR/results against its source and writes DIR/report (scores.json, scores.md, sheets).
    public static func run(dir: URL, only: Set<String>? = nil, options: ScoreOptions = .init(), sheets: Bool = true,
                           log: (String) -> Void = { print($0) }) throws -> [BenchRow] {
        let t0 = Date()
        let config = BenchConfig.load(dir)
        let methods = config.resolvedMethods(in: dir)
        // times.json per method, read once
        var times = [String: [String: Double]]()
        for m in methods {
            let url = dir.appendingPathComponent("results/\(m)/times.json")
            if let d = try? Data(contentsOf: url), let t = try? JSONDecoder().decode([String: Double].self, from: d) {
                times[m] = t
            }
        }
        var rows = [BenchRow]()
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            let source = try BenchSource.load(model.url)
            let sourceIndex = SurfaceIndex(positions: source.positions, triangles: source.triangulated())
            var missing = [String]()
            for method in methods {
                for target in config.targets {
                    let key = "\(model.name)-\(target)"
                    let url = dir.appendingPathComponent("results/\(method)/\(key).obj")
                    guard FileManager.default.fileExists(atPath: url.path) else { missing.append("\(method)/\(target)"); continue }
                    let result = try OBJ.read(url)
                    var score = Metrics.score(result, source: source, sourceIndex: sourceIndex, options: options)
                    score.seconds = times[method]?[key]
                    rows.append(BenchRow(model: model.name, method: method, target: target, score: score))
                    log(String(format: "%@ %@ %d: %d faces, %d poles, mean %.2f%%, worst %.2f%%, slivers %.1f%%, folds %d, holes %d",
                               model.name, method, target, score.faces, score.poles, score.meanError, score.worstError,
                               score.sliverPercent, score.folds, score.boundaryEdges))
                }
            }
            if !missing.isEmpty { log("\(model.name): missing \(missing.joined(separator: ", "))") }
        }
        let report = dir.appendingPathComponent("report")
        try FileManager.default.createDirectory(at: report, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rows).write(to: report.appendingPathComponent("scores.json"), options: .atomic)
        try markdown(rows).write(to: report.appendingPathComponent("scores.md"), atomically: true, encoding: .utf8)
        if sheets {
            do { try BenchSheets.render(dir: dir, rows: rows) } catch { log("sheets skipped: \(error)") }
        }
        log(String(format: "[perf] bench: %d results in %.2f s", rows.count, Date().timeIntervalSince(t0)))
        return rows
    }

    // MARK: report

    private static let headers = ["faces", "poles %", "slivers %", "folds", "holes", "non-manifold", "mean err %", "worst err %", "seconds"]

    private static func cells(_ s: RetopoScore) -> [Double?] {
        [Double(s.faces), s.poleShare, s.sliverPercent, Double(s.folds), Double(s.boundaryEdges),
         Double(s.nonManifoldEdges), s.meanError, s.worstError, s.seconds]
    }

    /// Integer columns: faces, folds, holes, non-manifold (indices 0, 3, 4, 5).
    private static func format(_ v: Double?, column: Int, mean: Bool) -> String {
        guard let v else { return "" }
        if [0, 3, 4, 5].contains(column) { return mean ? String(format: "%.0f", v) : String(Int(v)) }
        if column == 8 { return String(format: "%.1f", v) }
        return String(format: "%.1f", v)
    }

    /// Mean of each column over the rows (seconds only over rows that have them).
    private static func means(_ rows: [BenchRow]) -> [Double?] {
        var sum = [Double](repeating: 0, count: headers.count), n = [Int](repeating: 0, count: headers.count)
        for r in rows {
            for (i, v) in cells(r.score).enumerated() { if let v { sum[i] += v; n[i] += 1 } }
        }
        return (0..<headers.count).map { n[$0] > 0 ? sum[$0] / Double(n[$0]) : nil }
    }

    public static func markdown(_ rows: [BenchRow]) -> String {
        let models = Set(rows.map(\.model)), methods = Set(rows.map(\.method))
        var out = "# Retopology benchmark\n\n"
        out += "\(ISO8601DateFormatter().string(from: Date()).prefix(10)) · \(models.count) models · \(methods.count) methods\n"
        for target in Set(rows.map(\.target)).sorted() {
            let rs = rows.filter { $0.target == target }
            out += "\n## \(target) quads\n\nMean over the models each method finished; \"failed\" counts models with no result.\n\n"
            out += "| method | \(headers.joined(separator: " | ")) | wins | failed |\n"
            out += "|---|" + String(repeating: "---:|", count: headers.count + 2) + "\n"
            // wins: lowest meanError per model
            var best = [String: (method: String, err: Double)]()
            for r in rs {
                if let b = best[r.model], b.err <= r.score.meanError { continue }
                best[r.model] = (r.method, r.score.meanError)
            }
            for method in Set(rs.map(\.method)).sorted() {
                let mine = rs.filter { $0.method == method }
                let m = means(mine)
                let wins = best.values.filter { $0.method == method }.count
                let failed = models.count - Set(mine.map(\.model)).count
                out += "| \(method) | " + m.enumerated().map { format($1, column: $0, mean: true) }.joined(separator: " | ")
                    + " | \(wins) | \(failed) |\n"
            }
            out += "\n### \(target) quads, per model\n\n"
            out += "| model | method | \(headers.joined(separator: " | ")) |\n"
            out += "|---|---|" + String(repeating: "---:|", count: headers.count) + "\n"
            for r in rs.sorted(by: { ($0.model, $0.method) < ($1.model, $1.method) }) {
                out += "| \(r.model) | \(r.method) | "
                    + cells(r.score).enumerated().map { format($1, column: $0, mean: false) }.joined(separator: " | ") + " |\n"
            }
        }
        return out
    }
}
