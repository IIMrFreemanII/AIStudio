import CoreGraphics
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The workflow editor's sheets on the main window (docs/metalgraphics-migration-plan.md, phase 4.6): the mask editor,
/// and the XY plot, presented by the canvas's tree.

/// The mask editor: the picture, the strokes painted on it (and the mask it had), the brush.
@Model
public final class MaskModel {
    public var shown: Bool = false
    public var image: BitmapTexture? = nil
    /// The mask the picture had, painted over.
    public var base: CGImage? = nil
    public var strokes: [MaskStroke] = []
    public var brush: Float = 0.06
    public var erasing: Bool = false
    public var error: String = ""

    public init() {}

    /// Whether Use Mask has something to save.
    public var canUse: Bool { !self.strokes.isEmpty || self.base != nil }
}

/// One input an XY plot can vary: its node and input, keyed, and how the menu names it.
public struct PlotCandidate: Hashable, Sendable {
    public var key: String
    public var label: String
    public var isText: Bool

    public init(key: String, label: String, isText: Bool) {
        self.key = key
        self.label = label
        self.isText = isText
    }
}

/// The XY plot: the inputs each axis varies, the values it takes, and what they read as.
@Model
public final class PlotModel {
    public var shown: Bool = false
    public var candidates: [PlotCandidate] = []
    public var xKey: String = ""
    public var xText: String = ""
    public var xReplace: Bool = false
    public var yKey: String = ""
    public var yText: String = ""
    public var yReplace: Bool = false
    /// What each axis reads as ("1 · 2 · 3 · 4"), or why it doesn't; and the values field's hint.
    public var xInfo: String = ""
    public var yInfo: String = ""
    public var xFailed: Bool = false
    public var yFailed: Bool = false
    public var xPrompt: String = ""
    public var yPrompt: String = ""
    public var xIsText: Bool = false
    public var yIsText: Bool = false
    /// "4 × 1 = 4 images", when both axes read.
    public var summary: String = ""
    public var ready: Bool = false

    public init() {}

    public func title(_ key: String, none: Bool) -> String {
        if key.isEmpty { return none ? "None" : "Choose an input" }
        return self.candidates.first { $0.key == key }?.label ?? key
    }
}

/// One line of a cost sheet: what runs, how many jobs, on which GPU, for how long, for how much (formatted).
public struct CostGateLine: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var count: String
    public var gpu: String
    public var time: String
    public var cost: String

    public init(id: String, label: String, count: String, gpu: String, time: String, cost: String) {
        self.id = id
        self.label = label
        self.count = count
        self.gpu = gpu
        self.time = time
        self.cost = cost
    }
}

/// One way to run it: one GPU each, or several at once (sooner, dearer).
public struct CostGatePlan: Identifiable, Equatable, Sendable {
    public var id: String
    public var parallel: Int
    public var title: String
    public var help: String

    public init(id: String, parallel: Int, title: String, help: String) {
        self.id = id
        self.parallel = parallel
        self.title = title
        self.help = help
    }
}

/// A cost sheet: what a cloud run will spend before it runs, with Cancel and Run (the upscale, Studio and prompt
/// engine gates).
@Model
public final class CostGateModel {
    public var shown: Bool = false
    public var title: String = ""
    public var plans: [CostGatePlan] = []
    /// The chosen plan's `parallel`; 0 when there is no choice.
    public var chosen: Int = 0
    public var lines: [CostGateLine] = []
    public var totalTime: String = ""
    public var totalCost: String = ""
    public var notes: String = ""
    /// "Run (≈ $0.42)", or "Run" when the price isn't known.
    public var runTitle: String = "Run"
    /// The sheet's and Run's frames in the sheet (x, y, width, height): the Studio agent's `movie-cost-gate` and
    /// `movie-gate-run`.
    public var frame: SIMD4<Float> = .zero
    public var runFrame: SIMD4<Float> = .zero

    public init() {}
}

public enum SheetsAction: Sendable, Equatable {
    case useMask
    case cancelMask
    case queuePlot
    case cancelPlot
    case runGate
    case cancelGate
}

/// The sheets' models and the way back to main. Thread-safe.
public final class SheetsStore: @unchecked Sendable {
    public static let shared = SheetsStore()

    public let mask = MaskModel()
    public let plot = PlotModel()
    public let gate = CostGateModel()
    private let lock = NSLock()
    private var perform: @MainActor @Sendable (SheetsAction) -> Void = { _ in }

    public init() {}

    public func setActions(perform: @escaping @MainActor @Sendable (SheetsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: SheetsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// Paint an inpainting mask over a picture: white (shown red) regenerates, black stays. Use Mask saves it at the
/// picture's size and wires it in as inpainting.
@Component
public final class MaskEditorPanel: SingleChildElement {
    @Bindable let model: MaskModel
    let store: SheetsStore

    public init(store: SheetsStore = .shared) {
        self.model = store.mask
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Picker("", selection: $model.erasing) {
                    Text("Brush").tag(false)
                    Text("Eraser").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)
                Slider(value: $model.brush, in: 0.01 ... 0.25)
                    .accessibilityLabel("Brush size")
                    .frame(width: 140)
                Button("Undo Stroke") { self.undo() }
                    .buttonStyle(.bordered)
                    .disabled(self.model.strokes.isEmpty)
                Button("Clear") { self.clear() }.buttonStyle(.bordered)
                Spacer()
                Text(self.model.error).foregroundColor(.destructive).lineLimit(1)
                Button("Cancel") { self.store.request(.cancelMask) }.buttonStyle(.bordered)
                Button("Use Mask") { self.store.request(.useMask) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.canUse)
            }
            .padding(12)
            Divider()
            MaskPainter("Mask", image: self.model.image, strokes: self.model.strokes, base: self.model.base,
                        brush: self.model.brush, erasing: self.model.erasing, onStroke: self.stroked)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("Paint over the area to regenerate. Everything outside the mask stays pixel-identical.")
                .font(Theme.current.typography.subheadline)
                .foregroundColor(.secondaryLabel)
                .padding(8)
        }
        .frame(width: 760, height: 640)
    }

    func stroked(_ stroke: MaskStroke) { self.model.strokes.append(stroke) }

    func undo() { _ = self.model.strokes.popLast() }

    func clear() {
        self.model.strokes = []
        self.model.base = nil
    }
}

/// Sets up an XY plot: up to two inputs of the workflow and the values each takes; every cell is queued as its own job.
@Component
public final class PlotPanel: SingleChildElement {
    @Bindable let model: PlotModel
    let store: SheetsStore

    public init(store: SheetsStore = .shared) {
        self.model = store.plot
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("XY Plot").font(Theme.current.typography.title3)
                Text("X axis (columns)").font(Theme.current.typography.headline).padding(.top, 6)
                HStack(spacing: 8) {
                    Text("Input").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    Spacer()
                    Menu(self.model.title(self.model.xKey, none: false), items: self.xEntries)
                }
                HStack(spacing: 8) {
                    Text("Values").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    Spacer()
                    TextField("", text: $model.xText, prompt: self.model.xPrompt).frame(width: 280)
                }
                if self.model.xIsText {
                    Toggle("Search and replace in the current text", isOn: $model.xReplace)
                }
                Text(self.model.xInfo)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(self.model.xFailed ? .destructive : .secondaryLabel)
                    .lineLimit(2)
                Text("Y axis (rows)").font(Theme.current.typography.headline).padding(.top, 6)
                HStack(spacing: 8) {
                    Text("Input").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    Spacer()
                    Menu(self.model.title(self.model.yKey, none: true), items: self.yEntries)
                }
                if !self.model.yKey.isEmpty {
                    HStack(spacing: 8) {
                        Text("Values").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                        Spacer()
                        TextField("", text: $model.yText, prompt: self.model.yPrompt).frame(width: 280)
                    }
                }
                if self.model.yIsText {
                    Toggle("Search and replace in the current text", isOn: $model.yReplace)
                }
                Text(self.model.yInfo)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(self.model.yFailed ? .destructive : .secondaryLabel)
                    .lineLimit(2)
                Text("Each cell is queued as its own job; text encoding and other unchanged steps are reused from the cache. The finished grid is saved as one PNG with the graph embedded.")
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
                    .padding(.top, 6)
                Spacer()
            }
            .padding(20)
            Divider()
            HStack(spacing: 8) {
                Text(self.model.summary).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                Spacer()
                Button("Cancel") { self.store.request(.cancelPlot) }.buttonStyle(.bordered)
                Button("Queue Plot") { self.store.request(.queuePlot) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.ready)
            }
            .padding(16)
        }
        .frame(width: 540, height: 560)
    }

    func xEntries() -> [UIElement] { self.entries(none: false) { [model] key in model.xKey = key } }
    func yEntries() -> [UIElement] { self.entries(none: true) { [model] key in model.yKey = key } }

    private func entries(none: Bool, pick: @escaping (String) -> Void) -> [UIElement] {
        var out: [UIElement] = []
        if none { out.append(MenuItem("None") { pick("") }) }
        for c in self.model.candidates {
            let key = c.key
            out.append(MenuItem(c.label) { pick(key) })
        }
        return out
    }
}


/// A cost sheet: the title, the plans to pick from, the lines and total, the notes, Cancel and Run.
@Component
public final class CostGatePanel: SingleChildElement {
    @Bindable let model: CostGateModel
    let store: SheetsStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: SheetsStore = .shared) {
        self.model = store.gate
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.title).font(Theme.current.typography.title3)
            Text("This runs on a cloud GPU and costs money. Nothing starts until you press Run.")
                .font(Theme.current.typography.callout)
                .foregroundColor(.secondaryLabel)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CostGatePlans(model: self.model) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    Text("Work").frame(width: 170, alignment: .leading)
                    Text("Jobs").frame(width: 40, alignment: .leading)
                    Text("GPU").frame(width: 70, alignment: .leading)
                    Text("GPU time").frame(width: 70, alignment: .leading)
                    Spacer()
                    Text("Est.")
                }
                .font(Theme.current.typography.footnote)
                .foregroundColor(.tertiaryLabel)
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CostGateLines(model: self.model) }
                Divider()
                HStack(spacing: 14) {
                    Text("Total").font(Theme.current.typography.headline).frame(width: 308, alignment: .leading)
                    Text(self.model.totalTime).frame(width: 70, alignment: .leading)
                    Spacer()
                    Text(self.model.totalCost).font(Theme.current.typography.headline)
                }
            }
            .padding(12)
            .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
            if !self.model.notes.isEmpty {
                Text(self.model.notes)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.store.request(.cancelGate) }.buttonStyle(.bordered)
                Button(self.model.runTitle) { self.store.request(.runGate) }
                    .buttonStyle(.borderedProminent)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.runPlaced)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { if self.model.frame != frame { self.model.frame = frame } }
    func runPlaced(_ frame: SIMD4<Float>) { if self.model.runFrame != frame { self.model.runFrame = frame } }
}

/// One plan: its radio mark and title; a click chooses it.
@Component
public final class CostGatePlanRow: SingleChildElement {
    @Bindable let model: CostGateModel
    let plan: CostGatePlan

    public init(model: CostGateModel, plan: CostGatePlan) {
        self.model = model
        self.plan = plan
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.choose) {
            HStack(spacing: 8) {
                Text(self.model.chosen == self.plan.parallel ? "●" : "○")
                    .foregroundColor(self.model.chosen == self.plan.parallel ? .accent : .tertiaryLabel)
                Text(self.plan.title).font(Theme.current.typography.callout)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.plan.title)
        .help(self.plan.help)
    }

    func choose() { self.model.chosen = self.plan.parallel }
}

/// One line of the table.
@Component
public final class CostGateLineRow: SingleChildElement {
    let line: CostGateLine

    public init(line: CostGateLine) {
        self.line = line
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 14) {
            Text(self.line.label).lineLimit(1).frame(width: 170, alignment: .leading)
            Text(self.line.count).frame(width: 40, alignment: .leading)
            Text(self.line.gpu).lineLimit(1).frame(width: 70, alignment: .leading)
            Text(self.line.time).frame(width: 70, alignment: .leading)
            Spacer()
            Text(self.line.cost)
        }
    }
}

/// The sheet's plans, refreshed from the model by hand.
@Component
public final class CostGatePlans: SingleChildElement {
    let model: CostGateModel
    @State var plans: [CostGatePlan] = []

    public init(model: CostGateModel) {
        self.model = model
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 6, items: self.plans) { plan in CostGatePlanRow(model: self.model, plan: plan) }
    }

    public override func onMount(_ context: UIContext) {
        self.model.__observers(named: "plans").add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.model.__observers(named: "plans").remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let plans = self.model.plans
        if plans != self.plans { self.plans = plans }
    }
}

/// The sheet's lines, refreshed from the model by hand.
@Component
public final class CostGateLines: SingleChildElement {
    let model: CostGateModel
    @State var lines: [CostGateLine] = []

    public init(model: CostGateModel) {
        self.model = model
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 8, items: self.lines) { line in CostGateLineRow(line: line) }
    }

    public override func onMount(_ context: UIContext) {
        self.model.__observers(named: "lines").add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.model.__observers(named: "lines").remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let lines = self.model.lines
        if lines != self.lines { self.lines = lines }
    }
}
