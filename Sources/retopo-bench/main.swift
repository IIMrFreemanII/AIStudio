import ArgumentParser
import Foundation
import Retopo
import RetopoBench

struct RetopoBenchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retopo-bench",
        abstract: "Scores every remesh result in a bench folder against its source and writes a report with wireframe sheets.")

    @Argument(help: "Bench folder with models/, results/<method>/ and an optional bench.json.") var dir: String
    @Option(help: "Only these models (comma separated names).") var only: String?
    @Flag(name: .customLong("no-sheets"), help: "Skip the wireframe comparison sheets.") var noSheets = false
    @Option(help: "Surface samples per direction for the geometric error.") var samples = 60_000

    @Flag(name: .customLong("prep"), help: "Clean each model and resample it isotropically instead of scoring results.") var prep = false
    @Option(name: .customLong("prep-targets"), help: "Target vertex counts for --prep (comma separated).") var prepTargets = "5000,20000"

    func run() throws {
        var options = ScoreOptions()
        options.samples = samples
        let names = only.map { Set($0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }) }
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        if prep {
            let targets = prepTargets.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            _ = try Prep.run(dir: url, targets: targets, only: names)
            return
        }
        _ = try Bench.run(dir: url, only: names, options: options,
                          sheets: !noSheets)
    }
}

RetopoBenchCommand.main()
