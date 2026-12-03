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

    @Option(name: .customLong("rebuild"), help: "Surface rebuild in --prep: auto, always or never.") var rebuild = "auto"
    @Option(name: .customLong("rebuild-resolution"), help: "Grid cells along the longest side for --rebuild.") var rebuildResolution = 128
    @Option(name: .customLong("rebuild-close"), help: "Closing radius in voxels for --rebuild (0 = off).") var rebuildClose: Float = 3
    @Option(name: .customLong("rebuild-open"), help: "Opening radius in voxels for --rebuild (0 = off).") var rebuildOpen: Float = 0

    @Flag(name: .customLong("field"), help: "Compute the direction field on each prepped mesh (run --prep first).") var field = false
    @Option(name: .customLong("field-targets"), help: "Prep targets to use for --field (comma separated).") var fieldTargets = "5000,20000"
    @Option(name: .customLong("field-sharp"), help: "Sharp-edge angle in degrees for --field (0 = none).") var fieldSharp: Float = 40
    @Option(name: .customLong("field-feature"), help: "Pull toward sharp-edge directions in --field (1 = as strong as the neighbours, 0 = off).") var fieldFeature: Float = 1
    @Option(name: .customLong("field-min-feature"), help: "Sharp-edge groups with fewer edges are ignored in --field.") var fieldMinFeature = 4
    @Option(name: .customLong("field-curvature"), help: "Curvature guide weight for --field (0 = plain smoothing).") var fieldCurvature: Float = 0.2
    @Option(name: .customLong("field-iterations"), help: "Smoothing sweeps per level for --field.") var fieldIterations = 10
    @Flag(name: .customLong("field-cpu"), help: "Solve the field on the CPU only.") var fieldCPU = false
    @Flag(name: .customLong("field-compare"), help: "Also time a CPU solve and count poles without the curvature guide.") var fieldCompare = false

    @Flag(name: .customLong("remesh"), help: "Remesh every model with our own quad remesher into results/<--remesh-method>/ (targets from bench.json).") var remesh = false
    @Option(name: .customLong("remesh-method"), help: "Results folder name for --remesh.") var remeshMethod = "ours"
    @Option(name: .customLong("remesh-targets"), help: "Targets for --remesh (comma separated; default: bench.json).") var remeshTargets: String?
    @Option(name: .customLong("remesh-resolution"), help: "Dense mesh edges = quad size / this, for --remesh.") var remeshResolution: Float = 2
    @Option(name: .customLong("remesh-fill"), help: "Fill open loops up to this many edges (at the extraction scale), for --remesh.") var remeshFill = 24
    @Option(name: .customLong("remesh-zip"), help: "Zip longer open loops along chords up to this many lattice cells (0 = off), for --remesh.") var remeshZip: Float = 1.5
    @Flag(name: .customLong("bake"), help: "Unwrap and bake every results/ours remesh from its source GLB into baked/ours/ (run --remesh first).") var bake = false
    @Flag(name: .customLong("gallery"), help: "Render one lit picture of every source model into report/gallery.png.") var gallery = false
    @Flag(name: .customLong("bake-score"), help: "Render the source and every baked/<method>/ GLB and score the image error (report/bake.md).") var bakeScore = false
    @Option(name: .customLong("bake-size"), help: "Texels per side for --bake.") var bakeSize = 2048
    @Option(name: .customLong("bake-targets"), help: "Targets for --bake (comma separated; default: bench.json).") var bakeTargets: String?
    @Flag(name: .customLong("bake-cpu"), help: "Trace the bake's rays on the CPU.") var bakeCPU = false
    @Option(name: .customLong("remesh-symmetry"), help: "off, auto, x, y or z: remesh one half and mirror it, for --remesh.") var remeshSymmetry = "off"
    @Flag(name: .customLong("remesh-loops"), help: "Find face and body loops on renders (CharacterLoops) and use them as guides, for --remesh.") var remeshLoops = false
    @Option(name: .customLong("guide-snap"), help: "Move quad vertices this close to a guide onto it (quads), for --remesh.") var guideSnap: Float?
    @Option(name: .customLong("guide-weight"), help: "Guide pull on the direction field, for --remesh.") var guideWeight: Float?
    @Option(name: .customLong("guide-band"), help: "Guide pull reach (quads), for --remesh.") var guideBand: Float?
    @Option(name: .customLong("guide-hard"), help: "Lock directions this close to a guide (dense edges), for --remesh.") var guideHard: Float?
    @Option(name: .customLong("remesh-adaptive"), help: "0–1: smaller quads where the surface curves (and on thin parts), for --remesh.") var remeshAdaptive: Float = 0
    @Flag(name: .customLong("remesh-thickness"), help: "Smaller quads on parts thinner than two quads, for --remesh.") var remeshThickness = false
    @Option(name: .customLong("face-detail"), help: "With --remesh-loops: quad density on the found face (1 = none).") var faceDetail: Float = 1
    @Option(name: .customLong("remesh-layout"), help: "field or patches, for --remesh.") var remeshLayout = "field"
    @Option(name: .customLong("patch-resolution"), help: "Dense mesh edges per quad for --remesh-layout patches.") var patchResolution: Float?
    @Option(name: .customLong("patch-smoothing"), help: "Taubin passes on the patch field's mesh.") var patchSmoothing: Int?
    @Option(name: .customLong("remesh-field-iterations"), help: "Field smoothing sweeps per level, for --remesh.") var remeshFieldIterations: Int?
    @Option(name: .customLong("remesh-curvature"), help: "Curvature guide weight of the field, for --remesh.") var remeshCurvature: Float?
    @Option(name: .customLong("patch-gate"), help: "Patch quality gate as mean,worst segment stretch (default 1.5,4).") var patchGate: String?
    @Flag(name: .customLong("hard-surface"), help: "Quad edge loops follow the creases (Creases.find → guide curves), for --remesh.") var hardSurface = false
    @Option(name: .customLong("crease-min-quads"), help: "Ignore crease groups shorter than this many quads, for --hard-surface (default 2).") var creaseMinQuads: Float?
    @Flag(name: .customLong("crease-resample"), help: "Keep crease edges in the dense resample, for --hard-surface.") var creaseResample = false
    @Flag(name: .customLong("no-crease-lines"), help: "No lattice lines on creases (field + snap only), for --hard-surface.") var noCreaseLines = false
    @Option(name: .customLong("crease-join"), help: "Join crease pieces through junctions within this many degrees (default 35).") var creaseJoin: Float?
    @Option(name: .customLong("support-loops"), help: "Support loops beside each crease (count), for --hard-surface.") var supportLoopsCount: Int?
    @Option(name: .customLong("support-width"), help: "Support loop distance from the crease in quads (default 0.2).") var supportWidth: Float?
    @Option(name: .customLong("crease-angle"), help: "Crease angle in degrees for --hard-surface (default 40).") var creaseAngle: Float?
    @Flag(name: .customLong("remesh-mixed"), help: "Keep triangles instead of the pure-quad subdivision, for --remesh.") var remeshMixed = false

    func run() throws {
        var options = ScoreOptions()
        options.samples = samples
        let names = only.map { Set($0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }) }
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        if remesh {
            var ro = RemeshOptions()
            ro.fieldResolution = remeshResolution
            ro.pureQuads = !remeshMixed
            ro.extract.fillHoles = remeshFill
            ro.extract.zipChord = remeshZip
            if remeshSymmetry == "auto" { ro.autoSymmetry = true } else { ro.symmetry = SymmetryAxis(rawValue: remeshSymmetry) }
            ro.layout = RemeshLayout(rawValue: remeshLayout) ?? .field
            if let patchResolution { ro.patchResolution = patchResolution }
            if let patchSmoothing { ro.patchFieldSmoothing = patchSmoothing }
            if let g = patchGate?.split(separator: ",").compactMap({ Float(String($0)) }), g.count == 2 {
                ro.patchMaxMeanStretch = g[0]; ro.patchMaxWorstStretch = g[1]
            }
            ro.hardSurface.enabled = hardSurface
            if let creaseAngle { ro.hardSurface.crease.sharpAngle = creaseAngle }
            if let supportLoopsCount { ro.hardSurface.supportLoops = supportLoopsCount }
            if let supportWidth { ro.hardSurface.supportWidth = supportWidth }
            if let creaseMinQuads { ro.hardSurface.minQuads = creaseMinQuads }
            if creaseResample { ro.hardSurface.resampleCreases = true }
            if noCreaseLines { ro.hardSurface.latticeLines = false }
            if let creaseJoin { ro.hardSurface.crease.joinAngle = creaseJoin }
            if let remeshFieldIterations { ro.field.iterations = remeshFieldIterations }
            if let remeshCurvature { ro.field.curvatureWeight = remeshCurvature }
            ro.density.adaptive = remeshAdaptive
            ro.density.thickness = remeshThickness
            if let v = guideSnap { ro.guide.snap = v }
            if let v = guideWeight { ro.guide.weight = v }
            if let v = guideBand { ro.guide.band = v }
            if let v = guideHard { ro.guide.hard = v }
            let ts = remeshTargets?.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            _ = try RemeshBench.run(dir: url, only: names, options: ro, method: remeshMethod, targets: ts, loops: remeshLoops, faceDetail: faceDetail)
            return
        }
        if gallery { print(try BakeBench.gallery(dir: url, only: names).path); return }
        if bake || bakeScore {
            if bake {
                let ts = bakeTargets?.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                try BakeBench.run(dir: url, only: names, targets: ts, size: bakeSize, useGPU: !bakeCPU)
            }
            if bakeScore { try BakeBench.score(dir: url, only: names, sheets: !noSheets) }
            return
        }
        if prep {
            let targets = prepTargets.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let mode = RebuildMode(rawValue: rebuild) else { throw ValidationError("--rebuild must be auto, always or never") }
            _ = try Prep.run(dir: url, targets: targets, only: names, rebuild: mode, rebuildResolution: rebuildResolution,
                                closeRadius: rebuildClose, openRadius: rebuildOpen)
            if !field { return }
        }
        if field {
            let targets = fieldTargets.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            var fo = FieldOptions()
            fo.sharpAngle = fieldSharp; fo.minFeatureEdges = fieldMinFeature; fo.featureWeight = fieldFeature; fo.curvatureWeight = fieldCurvature
            fo.iterations = fieldIterations; fo.useGPU = !fieldCPU
            _ = try FieldBench.run(dir: url, targets: targets, only: names, options: fo, compare: fieldCompare)
            return
        }
        _ = try Bench.run(dir: url, only: names, options: options,
                          sheets: !noSheets)
    }
}

RetopoBenchCommand.main()
