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

public enum SheetsAction: Sendable, Equatable {
    case useMask
    case cancelMask
    case queuePlot
    case cancelPlot
}

/// The sheets' models and the way back to main. Thread-safe.
public final class SheetsStore: @unchecked Sendable {
    public static let shared = SheetsStore()

    public let mask = MaskModel()
    public let plot = PlotModel()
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

