import AppKit
import Foundation
import GraphRuntime
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import MovieCore
import Observation
import UniformTypeIdentifiers

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the workflow editor's MetalGraphics sheets (`SheetsStore`) in step with the app, on main
/// (docs/metalgraphics-migration-plan.md, phase 4.6): the mask editor, opened by the inspector's Paint Mask…
/// (`maskEditorTarget`), and the XY plot, opened by the title bar's button. Use Mask saves the painted mask and wires
/// it in; Queue Plot queues the plot.
@MainActor
package final class SheetsBridge {
    package static var current: SheetsBridge?

    private weak var model: AppModel?
    private let store: SheetsStore
    private var mask: MaskModel { self.store.mask }
    private var plot: PlotModel { self.store.plot }
    private var gate: CostGateModel { self.store.gate }
    private var watchers: [ModelWatcher] = []
    private var mirroring = false
    /// The picture being painted on, at its own size.
    private var picture: CGImage?
    private var candidates: [(node: String, input: String, type: SocketType, label: String)] = []

    package init(model: AppModel, store: SheetsStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        for observers in [store.mask.__observers(named: "*"), store.plot.__observers(named: "*"), store.gate.__observers(named: "*")] {
            let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
            observers.add(watcher, token: 0)
            self.watchers.append(watcher)
        }
        self.observe()
    }

    /// Opens the mask editor when the inspector asks for it, and a cost sheet when a run waits on one.
    private func observe() {
        guard let model else { return }
        let (target, gates) = withObservationTracking { () -> (MaskEditorTarget?, [CostGate?]) in
            (model.maskEditorTarget, [model.pendingCostGate, model.studioRunGate, model.promptEngineGate])
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        if let target, !self.mask.shown { self.openMask(target) }
        if target == nil, self.mask.shown { self.set { self.mask.shown = false } }
        self.showGate(gates)
    }

    // MARK: Cost gates

    /// Which of the app's three gates is shown: the upscale's, Studio's run, the prompt engine's.
    private var gateSource: Int?
    private var gateID: UUID?

    /// The first gate waiting, shown; none (cleared by Run, Cancel or the app itself), closed.
    private func showGate(_ gates: [CostGate?]) {
        guard let index = gates.firstIndex(where: { $0 != nil }), let gate = gates[index] else {
            if self.gate.shown { self.set { self.gate.shown = false } }
            self.gateSource = nil
            self.gateID = nil
            MoviesBridge.current?.syncAnchors()
            return
        }
        guard gate.id != self.gateID else { return }
        self.gateSource = index
        self.gateID = gate.id
        self.set { Self.fill(self.gate, with: gate) }
        // The Studio agent points at its Run (`movie-gate-run`).
        MoviesBridge.current?.syncAnchors()
    }

    /// The chosen plan's lines and total (the estimate's own lines when it offers no choice).
    private func readGate() {
        guard let gate = self.currentGate() else { return }
        self.set { Self.readLines(self.gate, of: gate) }
    }

    /// A cost sheet's model from a gate: its title, plans (one GPU unless several save real waiting), notes and
    /// lines, and shown. Also the character LoRA's gate (`CharactersBridge`), on a model of its own.
    static func fill(_ model: CostGateModel, with gate: CostGate) {
        let e = gate.estimate
        // The estimate's own pick (one GPU unless several save real waiting).
        let chosen = e.plans.first { $0.lines == e.lines }?.parallel ?? e.plans.first?.parallel ?? 0
        model.title = e.title
        model.plans = e.plans.count > 1 ? e.plans.map { plan in
            let gpus = plan.parallel == 1 ? "One GPU each" : "Up to \(plan.parallel) GPUs at once"
            return CostGatePlan(
                id: "\(gate.id)-\(plan.parallel)", parallel: plan.parallel,
                title: "\(gpus) · ≈ \(CostEstimate.format(plan.usd)) · done in ~\(Self.time(plan.wallSeconds))",
                help: plan.parallel == 1 ? "Cheapest: one GPU per kind of job, the jobs one after another"
                    : "Sooner: each extra GPU loads the model and stays up after its last job, so it costs more")
        } : []
        model.chosen = chosen
        model.notes = e.notes.map { "• " + $0 }.joined(separator: "\n")
        model.shown = true
        Self.readLines(model, of: gate)
    }

    /// The chosen plan's lines and total (the estimate's own lines when it offers no choice).
    static func readLines(_ model: CostGateModel, of gate: CostGate) {
        let e = gate.estimate
        let lines = e.plans.first { $0.parallel == model.chosen }?.lines ?? e.lines
        let usd = lines.reduce(0) { $0 + $1.usd }, seconds = lines.reduce(0) { $0 + $1.seconds }
        let id = "\(gate.id)-\(model.chosen)"
        put(model, \.lines, lines.enumerated().map { i, line in
            CostGateLine(id: "\(id)-\(i)", label: line.label, count: "\(line.count)", gpu: line.gpu,
                         time: Self.time(line.seconds), cost: CostEstimate.format(line.usd))
        })
        put(model, \.totalTime, Self.time(seconds))
        put(model, \.totalCost, "≈ " + CostEstimate.format(usd))
        // No amount when the price isn't known (the notes say so), rather than "≈ $0.00".
        put(model, \.runTitle, usd > 0 ? "Run (≈ \(CostEstimate.format(usd)))" : "Run")
    }

    private func currentGate() -> CostGate? {
        guard let model, let source = self.gateSource else { return nil }
        return [model.pendingCostGate, model.studioRunGate, model.promptEngineGate][source]
    }

    private func clearGate() {
        guard let model, let source = self.gateSource else { return }
        switch source {
        case 0: model.pendingCostGate = nil
        case 1: model.studioRunGate = nil
        default: model.promptEngineGate = nil
        }
    }

    /// Run: the sheet closes, the chosen plan is told, the run starts.
    @discardableResult package func runGate() -> Bool {
        guard let gate = self.currentGate() else { return false }
        let plan = gate.estimate.plans.isEmpty ? nil : self.gate.chosen
        self.clearGate()
        if let plan { gate.choose(plan) }
        gate.run()
        return true
    }

    package func cancelGate() { self.clearGate() }

    /// "1:05", "0:08", "1:02:05".
    static func time(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func set(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The tree wrote: a sheet closed (Escape), or the plot's fields changed.
    private func treeChanged() {
        guard !self.mirroring, let model else { return }
        if !self.mask.shown, model.maskEditorTarget != nil { model.maskEditorTarget = nil }
        // Escape closed the cost sheet: Cancel. A plan chosen: its lines.
        if !self.gate.shown, self.gateSource != nil { self.clearGate() }
        if self.gate.shown { self.readGate() }
        if self.plot.shown { self.readPlot() }
    }

    // MARK: Mask

    private func openMask(_ target: MaskEditorTarget) {
        guard let model else { return }
        let image = Self.load(URL(fileURLWithPath: target.imagePath))
        self.picture = image
        self.set {
            self.mask.image = image.flatMap { ImageManager.shared.texture(for: $0) }
            self.mask.base = model.maskPath.flatMap { Self.load(URL(fileURLWithPath: $0)) }
            self.mask.strokes = []
            self.mask.erasing = false
            self.mask.error = image == nil ? "The picture could not be read." : ""
            self.mask.shown = true
        }
    }

    /// Rasterises the base mask and the strokes at the picture's size, saves it and wires it in as inpainting.
    @discardableResult package func useMask() -> Bool {
        guard let model, let image = self.picture,
              let mask = MaskRaster.render(strokes: self.mask.strokes, base: self.mask.base, width: image.width, height: image.height)
        else { return false }
        do {
            let dir = model.maskDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let url = dir.appendingPathComponent("mask-\(stamp).png")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(dest, mask, nil)
            guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
            model.setMask(url, undoManager: model.activeUndoManager)
            model.groupAddedChain(.inpaint)
            model.reloadAssets()
            self.closeMask()
            return true
        } catch {
            self.set { self.mask.error = "Could not save mask: \(error.localizedDescription)" }
            return false
        }
    }

    package func closeMask() {
        self.set { self.mask.shown = false }
        self.model?.maskEditorTarget = nil
    }

    static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    // MARK: XY plot

    /// Opens the XY plot: X the first Sampler's seed (four seeds from the current one), Y none.
    package func openPlot() {
        guard let model else { return }
        self.candidates = model.plotCandidates
        self.set {
            self.plot.candidates = self.candidates.map { PlotCandidate(key: "\($0.node)\u{1F}\($0.input)", label: $0.label, isText: $0.type == .string) }
            self.plot.xKey = ""
            self.plot.xText = ""
            self.plot.xReplace = false
            self.plot.yKey = ""
            self.plot.yText = ""
            self.plot.yReplace = false
            if let s = self.candidates.first(where: { model.graph[$0.node]?.type == "Sampler" && $0.input == "seed" }) {
                self.plot.xKey = "\(s.node)\u{1F}\(s.input)"
                let cur: Int = { if case .int(let v)? = model.literal(s.node, s.input) { return v }; return 1 }()
                self.plot.xText = "\(cur)-\(cur + 3)"
            } else if let first = self.candidates.first {
                self.plot.xKey = "\(first.node)\u{1F}\(first.input)"
            }
            self.plot.shown = true
        }
        self.readPlot()
    }

    private func candidate(_ key: String) -> (node: String, input: String, type: SocketType, label: String)? {
        let parts = key.split(separator: "\u{1F}", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return self.candidates.first { $0.node == parts[0] && $0.input == parts[1] }
    }

    private func axis(_ key: String, _ text: String, _ replace: Bool) -> Result<PlotAxis, Error>? {
        guard let model, let c = self.candidate(key), !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return Result {
            try PlotAxis.parse(text, type: c.type, node: c.node, input: c.input, current: model.literal(c.node, c.input),
                               searchReplace: replace)
        }
    }

    private func prompt(_ key: String, replace: Bool) -> String {
        switch self.candidate(key)?.type {
        case .int?: return "1-4, 7  or  4-12:4"
        case .float?: return "0.3, 0.5  or  0.2-0.6:0.1"
        case .bool?: return "true, false"
        default: return replace ? "first word, replacement, …" : "option | option | …"
        }
    }

    /// What each axis reads as, the count, and whether it can be queued.
    private func readPlot() {
        let x = self.axis(self.plot.xKey, self.plot.xText, self.plot.xReplace)
        let y = self.plot.yKey.isEmpty ? nil : self.axis(self.plot.yKey, self.plot.yText, self.plot.yReplace)
        func info(_ r: Result<PlotAxis, Error>?) -> (String, Bool) {
            switch r {
            case .failure(let e)?: return (String(describing: e), true)
            case .success(let a)?: return (a.labels.joined(separator: " · "), false)
            case nil: return ("", false)
            }
        }
        let (xi, xf) = info(x), (yi, yf) = info(y)
        var ready = false
        var summary = ""
        if case .success(let xa)? = x {
            if self.plot.yKey.isEmpty {
                ready = true
                summary = "\(xa.values.count) × 1 = \(xa.values.count) images"
            } else if case .success(let ya)? = y {
                ready = true
                summary = "\(xa.values.count) × \(ya.values.count) = \(xa.values.count * ya.values.count) images"
            }
        }
        self.set {
            put(self.plot, \.xInfo, xi)
            put(self.plot, \.xFailed, xf)
            put(self.plot, \.yInfo, yi)
            put(self.plot, \.yFailed, yf)
            put(self.plot, \.xPrompt, self.prompt(self.plot.xKey, replace: self.plot.xReplace))
            put(self.plot, \.yPrompt, self.prompt(self.plot.yKey, replace: self.plot.yReplace))
            put(self.plot, \.xIsText, self.candidate(self.plot.xKey)?.type == .string)
            put(self.plot, \.yIsText, self.candidate(self.plot.yKey)?.type == .string)
            put(self.plot, \.summary, summary)
            put(self.plot, \.ready, ready)
        }
    }

    /// Queues the plot, as Queue Plot does. False when an axis does not read.
    @discardableResult package func queuePlot() -> Bool {
        guard let model, case .success(let xa)? = self.axis(self.plot.xKey, self.plot.xText, self.plot.xReplace) else { return false }
        var ya: PlotAxis?
        if !self.plot.yKey.isEmpty {
            guard case .success(let a)? = self.axis(self.plot.yKey, self.plot.yText, self.plot.yReplace) else { return false }
            ya = a
        }
        model.enqueuePlot(PlotSpec(x: xa, y: ya))
        self.set { self.plot.shown = false }
        return true
    }

    package func closePlot() { self.set { self.plot.shown = false } }

    package func perform(_ action: SheetsAction) {
        switch action {
        case .useMask: self.useMask()
        case .cancelMask: self.closeMask()
        case .queuePlot: self.queuePlot()
        case .cancelPlot: self.closePlot()
        case .runGate: self.runGate()
        case .cancelGate: self.cancelGate()
        }
    }
}
