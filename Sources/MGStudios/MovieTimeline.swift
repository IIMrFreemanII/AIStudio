import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI
import simd

/// The timeline's sizes: the canvas's numbers, named.
public enum MovieTimelineMetrics {
    public static let rulerHeight: Float = 18
    /// From the ruler's bottom to the clips' lane.
    public static let laneGap: Float = 6
    public static let laneHeight: Float = 64
    /// From the lane's bottom to the first sound row.
    public static let soundGap: Float = 10
    public static let soundHeight: Float = 18
    public static let soundSpacing: Float = 4
    public static let bottom: Float = 8
    /// Room past the last clip (a drop there moves a clip to the end).
    public static let tail: Float = 80
    public static let minWidth: Float = 300
    public static let minClipWidth: Float = 12
    public static let minSoundWidth: Float = 6
    /// How close to a clip's edge a press trims it.
    public static let edgeHit: Float = 6
    public static let handleWidth: Float = 5
    /// How far a press moves before it drags.
    public static let dragSlop: Float = 4
    public static let clipRadius: Float = 5
    public static let soundRadius: Float = 4
    /// The shortest a clip may be trimmed to, seconds: `MovieTimeline.minimumClip` in MovieCore (keep them equal).
    public static let minimumClip: Double = 0.5
    /// How far past the visible part clips are still drawn, points.
    public static let cullMargin: Float = 120

    /// The lane's top.
    public static var laneTop: Float { rulerHeight + laneGap }

    /// Seconds between the ruler's ticks at `zoom` points per second.
    public static func step(_ zoom: Double) -> Double { zoom >= 120 ? 1 : zoom >= 50 ? 2 : 5 }
}

/// The edit's timeline, drawn in one pass (docs/metalgraphics-migration-plan.md, phase 5.7): a ruler, the clips on one
/// lane as long as they play (posters, number, length, how each starts, trim handles, the selection), the sounds under
/// them by kind, and the playhead. It is controlled: it shows what it is given and reports what the pointer did, once
/// a drag ends.
///
/// - A click on a clip selects it (`onSelect`), a double click opens it (`onOpen`); a drag of its body moves it
///   (drawn at the pointer while dragging, `onMove(shot, before:)` on release, "" for the end); a drag of an edge
///   trims it (drawn trimmed while dragging, `onTrim(shot, start, end)` on release).
/// - A click or a drag on the ruler seeks (`onSeek`); a double click on a sound opens it (`onOpenSound`).
///
/// Only the part in view (`setViewport`) is drawn. Text is shaped when it changes, posters uploaded once.
public final class MovieTimelineView: UIRenderableElement, Hittable {
    public private(set) var content = MovieTimelineContent()
    public private(set) var zoom: Double = 90
    public private(set) var position: Double = 0
    public private(set) var selected: String = ""
    /// The width it fills at least (the scroll view's).
    public private(set) var minWidth: Float = MovieTimelineMetrics.minWidth
    /// The part of the window it shows (its scroll view's left and right edges, window points).
    public private(set) var viewport = float2(-.greatestFiniteMagnitude, .greatestFiniteMagnitude)

    public var onSelect: ((String) -> Void)?
    public var onOpen: ((String) -> Void)?
    public var onMove: ((String, String) -> Void)?
    public var onTrim: ((String, Double, Double) -> Void)?
    public var onSeek: ((Double) -> Void)?
    public var onOpenSound: ((String) -> Void)?
    /// Where time 0 and the lane are in the window after each placement: x of 0 s, the lane's top, the film's width
    /// and the lane's height (for automation, which drags clips by their times).
    public var onPlaced: ((SIMD4<Float>) -> Void)?

    // Hittable
    public var onTap: ((Input) -> Void)? { nil }
    public var onHover: ((Bool, Input) -> Void)? { nil }
    public private(set) var onPress: ((Bool, Input) -> Void)?
    public private(set) var onDrag: ((Input) -> Void)?
    public var pointer: PointerHandlers?
    public var isHovered = false
    public var isPressed = false
    public private(set) var hitPosition = float2.zero
    public private(set) var hitSize = float2.zero
    fileprivate weak var context: UIContext?

    // What the content makes once
    /// Each sound's row under the lane.
    private var soundRows: [Int] = []
    private var rowCount = 0
    private var posterImages: [String: NSImage] = [:]
    private var posterTextures: [String: BitmapTexture] = [:]
    private var numberLayouts: [TextLayout] = []
    private var lengthLayouts: [TextLayout] = []
    private var lengthTexts: [String] = []
    private var soundLayouts: [TextLayout?] = []
    private var tickLayouts: [Int: TextLayout] = [:]
    private var lastPlaced = SIMD4<Float>(repeating: -1)

    // A press, and the drag it became
    private enum Gesture { case none, seek, clip(Int), trimStart(Int), trimEnd(Int), sound(Int) }
    private var gesture = Gesture.none
    private var pressPoint = float2.zero
    private var pressCount = 1
    private var dragging = false
    /// The dragged clip's grab point within it, and where the pointer is now (element points).
    private var grab: Float = 0
    private var dragX: Float = 0
    /// Trims while an edge is dragged, seconds.
    private var dragStart: Double = 0
    private var dragEnd: Double = 0
    /// Where a moved clip would land: before this clip's index (`clips.count` for the end).
    private var dropIndex = 0
    /// The clip under the pointer, for the context menu.
    public private(set) var hoveredClip: String = ""

    public override init() {
        super.init()
        self.onPress = { [unowned self] down, input in
            if down { self.pressDown(input) } else { self.pressUp(input) }
        }
        self.onDrag = { [unowned self] input in self.dragged(input) }
        let pointer = PointerHandlers()
        pointer.onContinuousHover = { [unowned self] phase in self.hovered(phase) }
        self.pointer = pointer
    }

    // MARK: Setters

    public func setContent(_ value: MovieTimelineContent, _ context: UIContext) {
        guard value != self.content else { return }
        let sized = value.duration != self.content.duration || self.rows(value.sounds).count != self.rowCount
        self.content = value
        self.rebuildContent()
        if sized { context.invalidateLayout(of: self) } else { context.invalidate(.render) }
    }

    public func setZoom(_ value: Double, _ context: UIContext) {
        let value = min(max(value, 10), 480)
        guard value != self.zoom else { return }
        self.zoom = value
        // Sound labels fit their widths.
        self.rebuildSoundLabels()
        context.invalidateLayout(of: self)
    }

    public func setPosition(_ value: Double, _ context: UIContext) {
        guard value != self.position else { return }
        self.position = value
        context.invalidate(.render)
    }

    public func setSelected(_ value: String, _ context: UIContext) {
        guard value != self.selected else { return }
        self.selected = value
        context.invalidate(.render)
    }

    public func setMinWidth(_ value: Float, _ context: UIContext) {
        guard abs(value - self.minWidth) > 0.5 else { return }
        self.minWidth = value
        context.invalidateLayout(of: self)
    }

    public func setViewport(_ value: float2, _ context: UIContext) {
        guard value != self.viewport else { return }
        self.viewport = value
        context.invalidate(.render)
    }

    /// The posters' pictures by path; each is uploaded once.
    public func setPosters(_ value: [String: NSImage], _ context: UIContext) {
        guard value != self.posterImages else { return }
        self.posterImages = value
        for (key, image) in value where self.posterTextures[key] == nil {
            if let texture = ImageManager.shared.texture(for: image) { self.posterTextures[key] = texture }
        }
        for key in self.posterTextures.keys where value[key] == nil { self.posterTextures[key] = nil }
        context.invalidate(.render)
    }

    // MARK: Content

    /// Each sound's row: the kinds in order (a clip's own, dialogue, effects, music), each as many rows as it overlaps.
    private func rows(_ sounds: [MovieTimelineSound]) -> [Int] {
        var base: [String: Int] = [:]
        var next = 0
        for kind in Self.kinds {
            let n = (sounds.filter { $0.kind == kind }.map(\.track).max() ?? -1) + 1
            base[kind] = next
            next += n
        }
        return sounds.map { (base[$0.kind] ?? 0) + $0.track }
    }

    static let kinds = ["clip", "dialogue", "effects", "music"]

    private func rebuildContent() {
        self.soundRows = self.rows(self.content.sounds)
        self.rowCount = (self.soundRows.max() ?? -1) + 1
        let type = Theme.current.typography
        self.numberLayouts = self.content.clips.map { Self.line("\($0.number)", type.footnote.bold()) }
        self.lengthTexts = self.content.clips.map { Self.seconds($0.duration) }
        self.lengthLayouts = self.lengthTexts.map { Self.line($0, type.footnote) }
        self.rebuildSoundLabels()
        // A clip dragged away while its content changed: the drag ends here.
        if case .clip(let i) = self.gesture, i >= self.content.clips.count { self.gesture = .none }
    }

    private func rebuildSoundLabels() {
        let font = Theme.current.typography.footnote
        self.soundLayouts = self.content.sounds.map { s in
            Float(s.duration * self.zoom) >= 36 ? Self.line(s.label, font) : nil
        }
    }

    static func line(_ text: String, _ font: TextFont) -> TextLayout {
        layoutText(text, style: TextStyle(fontSize: font.size, font: font.font), keepsFirstLine: true)
    }

    /// "3 s", "2.5 s".
    static func seconds(_ s: Double) -> String {
        let r = (s * 10).rounded() / 10
        return r == r.rounded() ? "\(Int(r)) s" : String(format: "%.1f s", r)
    }

    // MARK: Layout

    public var contentHeight: Float {
        let m = MovieTimelineMetrics.self
        let sounds = self.rowCount > 0 ? m.soundGap + Float(self.rowCount) * (m.soundHeight + m.soundSpacing) : 0
        return m.laneTop + m.laneHeight + sounds + m.bottom
    }

    public var contentWidth: Float {
        max(Float(self.content.duration * self.zoom) + MovieTimelineMetrics.tail, self.minWidth, MovieTimelineMetrics.minWidth)
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        context.registerRenderableView(self)
        context.registerHittableView(self)
    }

    public override func unmount(_ context: UIContext) {
        context.unregisterHittableView(self)
        context.unregisterRenderableView(self)
        self.gesture = .none
        self.dragging = false
        self.context = nil
    }

    public override func sizeThatFits(_ proposal: ProposedSize) -> float2 { float2(self.contentWidth, self.contentHeight) }

    public override func calcSize(_ proposal: ProposedSize) -> float2 {
        self.hitSize = self.sizeThatFits(proposal)
        return self.hitSize
    }

    public override func getSize() -> float2 { self.hitSize }

    public override func calcPosition(_ position: float2) {
        self.hitPosition = position
        let placed = SIMD4<Float>(position.x, position.y + MovieTimelineMetrics.laneTop, Float(self.content.duration * self.zoom),
                                  MovieTimelineMetrics.laneHeight)
        if placed != self.lastPlaced {
            self.lastPlaced = placed
            self.onPlaced?(placed)
        }
    }

    public override var paintBounds: ClipRect? { ClipRect(position: self.hitPosition, size: self.hitSize) }

    public func hitTest(_ point: float2) -> Bool {
        let p = point - self.hitPosition
        return p.x >= 0 && p.y >= 0 && p.x < self.hitSize.x && p.y < self.hitSize.y
    }

    // MARK: Geometry, element points

    private func clipX(_ i: Int) -> Float { Float(self.content.clips[i].start * self.zoom) }
    private func clipWidth(_ i: Int) -> Float {
        max(Float(self.content.clips[i].duration * self.zoom), MovieTimelineMetrics.minClipWidth)
    }

    private func soundTop(_ row: Int) -> Float {
        let m = MovieTimelineMetrics.self
        return m.laneTop + m.laneHeight + m.soundGap + Float(row) * (m.soundHeight + m.soundSpacing)
    }

    /// The topmost clip at `x` on the lane.
    private func clip(at x: Float) -> Int? {
        var found: Int?
        for i in self.content.clips.indices where x >= self.clipX(i) && x <= self.clipX(i) + self.clipWidth(i) { found = i }
        return found
    }

    private func sound(at p: float2) -> Int? {
        let m = MovieTimelineMetrics.self
        for (i, s) in self.content.sounds.enumerated() {
            let top = self.soundTop(self.soundRows[i])
            let x = Float(s.start * self.zoom), w = max(Float(s.duration * self.zoom), m.minSoundWidth)
            if p.y >= top, p.y <= top + m.soundHeight, p.x >= x, p.x <= x + w { return i }
        }
        return nil
    }

    // MARK: Input

    private func hovered(_ phase: HoverPhase) {
        guard case .active(let p) = phase else {
            self.hoveredClip = ""
            return
        }
        let m = MovieTimelineMetrics.self
        var style: PointerStyle? = nil
        if p.y >= m.laneTop, p.y <= m.laneTop + m.laneHeight, let i = self.clip(at: p.x) {
            self.hoveredClip = self.content.clips[i].id
            let x = self.clipX(i), w = self.clipWidth(i)
            if p.x - x <= m.edgeHit || x + w - p.x <= m.edgeHit { style = .columnResize }
        } else {
            self.hoveredClip = ""
        }
        if self.pointer?.pointerStyle != style, !self.dragging { self.pointer?.pointerStyle = style }
    }

    private func pressDown(_ input: Input) {
        let m = MovieTimelineMetrics.self
        let p = input.mousePosition - self.hitPosition
        self.pressPoint = p
        self.pressCount = max(input.clickCount, 1)
        self.dragging = false
        self.dragStart = 0
        self.dragEnd = 0
        if p.y < m.rulerHeight {
            self.gesture = .seek
            self.seek(p.x)
        } else if p.y >= m.laneTop, p.y <= m.laneTop + m.laneHeight, let i = self.clip(at: p.x) {
            let x = self.clipX(i), w = self.clipWidth(i)
            if p.x - x <= m.edgeHit { self.gesture = .trimStart(i) }
            else if x + w - p.x <= m.edgeHit { self.gesture = .trimEnd(i) }
            else { self.gesture = .clip(i) }
            self.grab = p.x - x
        } else if let i = self.sound(at: p) {
            self.gesture = .sound(i)
        } else {
            self.gesture = .none
        }
    }

    private func dragged(_ input: Input) {
        let p = input.mousePosition - self.hitPosition
        switch self.gesture {
        case .seek:
            self.seek(p.x)
        case .clip(let i):
            if !self.dragging, abs(p.x - self.pressPoint.x) < MovieTimelineMetrics.dragSlop { return }
            self.dragging = true
            self.dragX = p.x
            self.dropIndex = self.drop(for: i, at: p.x - self.grab + self.clipWidth(i) * 0.5)
            self.context?.invalidate(.render)
        case .trimStart(let i), .trimEnd(let i):
            if !self.dragging, abs(p.x - self.pressPoint.x) < 1 { return }
            self.dragging = true
            let c = self.content.clips[i]
            let dt = Double(p.x - self.pressPoint.x) / self.zoom
            let room = c.duration - MovieTimelineMetrics.minimumClip
            if case .trimStart = self.gesture {
                self.dragStart = max(-c.trimStart, min(room, dt))
            } else {
                self.dragEnd = max(-(c.sourceDuration - c.trimStart - c.duration), min(room, -dt))
            }
            self.context?.invalidate(.render)
        default:
            break
        }
    }

    private func pressUp(_ input: Input) {
        let gesture = self.gesture
        let dragging = self.dragging
        self.gesture = .none
        self.dragging = false
        switch gesture {
        case .clip(let i) where i < self.content.clips.count:
            let id = self.content.clips[i].id
            if dragging {
                self.context?.invalidate(.render)
                // Dropped where it was: nothing moves.
                guard self.dropIndex != i, self.dropIndex != i + 1 else { return }
                let before = self.dropIndex < self.content.clips.count ? self.content.clips[self.dropIndex].id : ""
                self.onMove?(id, before)
            } else if self.pressCount >= 2 {
                self.onOpen?(id)
            } else {
                self.onSelect?(id)
            }
        case .trimStart(let i) where i < self.content.clips.count, .trimEnd(let i) where i < self.content.clips.count:
            let c = self.content.clips[i]
            if dragging {
                let s = max(0, c.trimStart + self.dragStart), e = max(0, c.trimEnd + self.dragEnd)
                self.dragStart = 0
                self.dragEnd = 0
                self.context?.invalidate(.render)
                self.onTrim?(c.id, (s * 100).rounded() / 100, (e * 100).rounded() / 100)
            } else if self.pressCount >= 2 {
                self.onOpen?(c.id)
            } else {
                self.onSelect?(c.id)
            }
        case .sound(let i) where i < self.content.sounds.count:
            if self.pressCount >= 2 { self.onOpenSound?(self.content.sounds[i].id) }
        default:
            break
        }
    }

    private func seek(_ x: Float) {
        let t = min(max(Double(x) / self.zoom, 0), self.content.duration)
        self.onSeek?(t)
    }

    /// Where a clip dragged with its middle at `x` lands: before the first other clip whose middle is past it.
    private func drop(for dragged: Int, at x: Float) -> Int {
        for i in self.content.clips.indices where i != dragged {
            if x < self.clipX(i) + self.clipWidth(i) * 0.5 { return i }
        }
        return self.content.clips.count
    }

    // MARK: Drawing

    public override func render(_ renderer: Graphics2D, _ effect: EffectState) {
        guard effect.opacity > 0, self.hitSize.min() > 0 else { return }
        let m = MovieTimelineMetrics.self
        let s = effect.scale
        let opacity = effect.opacity
        let origin = effect.apply(to: self.hitPosition) - renderer.size * 0.5
        let radii = renderer.theme.radii
        // What is in view, element points.
        let lo = self.viewport.x - self.hitPosition.x - m.cullMargin
        let hi = self.viewport.y - self.hitPosition.x + m.cullMargin
        func color(_ c: float4, _ a: Float = 1) -> float4 { renderer.resolve(c).withAlpha(renderer.resolve(c).w * a * opacity) }

        renderer.draw(roundedRect: origin, size: self.hitSize * s, radii: float4(repeating: radii.md * s), color: color(.fill))

        // The ruler: a tick and its time every `step` seconds, in view.
        let step = m.step(self.zoom)
        let tertiary = color(.tertiaryLabel), secondary = color(.secondaryLabel)
        var t = (Double(max(lo, 0)) / self.zoom / step).rounded(.down) * step
        let end = min(Double(hi) / self.zoom, self.content.duration + 1)
        while t <= end {
            let x = Float(t * self.zoom)
            renderer.draw(roundedRect: origin + float2(x, m.rulerHeight - 6) * s, size: float2(1, 6) * s, radii: .zero, color: tertiary)
            let key = Int(t.rounded())
            let label: TextLayout
            if let cached = self.tickLayouts[key] { label = cached } else {
                label = Self.line(Self.clock(key), Theme.current.typography.footnote)
                self.tickLayouts[key] = label
            }
            renderer.draw(textLayout: label, at: origin + float2(x + 3, max(0, (m.rulerHeight - 6 - label.size.y) * 0.5)) * s,
                          color: secondary, scale: s)
            t += step
        }

        // The clips.
        var draggedIndex = -1
        if self.dragging, case .clip(let i) = self.gesture { draggedIndex = i }
        var trimIndex = -1
        if self.dragging {
            if case .trimStart(let i) = self.gesture { trimIndex = i }
            if case .trimEnd(let i) = self.gesture { trimIndex = i }
        }
        for i in self.content.clips.indices where i != draggedIndex {
            var x = self.clipX(i), w = self.clipWidth(i)
            if i == trimIndex {
                x += Float(self.dragStart * self.zoom)
                w = max(Float((self.content.clips[i].duration - self.dragStart - self.dragEnd) * self.zoom), m.minClipWidth)
            }
            guard x + w >= lo, x <= hi else { continue }
            self.drawClip(i, x: x, width: w, alpha: 1, origin: origin, scale: s, opacity: opacity, renderer: renderer,
                          trimmed: i == trimIndex)
        }

        // The sounds under the lane.
        for (i, sound) in self.content.sounds.enumerated() {
            let x = Float(sound.start * self.zoom), w = max(Float(sound.duration * self.zoom), m.minSoundWidth)
            guard x + w >= lo, x <= hi else { continue }
            let tint = Self.tint(sound.kind)
            let at = origin + float2(x, self.soundTop(self.soundRows[i])) * s
            let size = float2(w, m.soundHeight) * s
            renderer.draw(roundedRect: at, size: size, radii: float4(repeating: m.soundRadius * s), color: color(tint, 0.22))
            renderer.draw(roundedRect: at, size: size, radii: float4(repeating: m.soundRadius * s), color: color(tint, 0.6),
                          strokeWidth: 1 * s)
            if let label = self.soundLayouts[i], label.size.x + 10 <= w {
                renderer.draw(textLayout: label, at: at + float2(5, (m.soundHeight - label.size.y) * 0.5) * s,
                              color: color(tint), scale: s)
            }
        }

        // A clip being moved: where it would land, and the clip at the pointer.
        if draggedIndex >= 0 {
            let dropX: Float = self.dropIndex < self.content.clips.count ? self.clipX(self.dropIndex) : Float(self.content.duration * self.zoom)
            renderer.draw(roundedRect: origin + float2(dropX - 1.5, m.laneTop - 2) * s, size: float2(3, m.laneHeight + 4) * s,
                          radii: float4(repeating: 1.5 * s), color: color(.accent))
            self.drawClip(draggedIndex, x: self.dragX - self.grab, width: self.clipWidth(draggedIndex), alpha: 0.75, origin: origin,
                          scale: s, opacity: opacity, renderer: renderer, trimmed: false)
        }

        // The playhead.
        let px = Float(self.position * self.zoom)
        if px >= lo, px <= hi {
            renderer.draw(roundedRect: origin + float2(px - 1, 0) * s, size: float2(2, self.hitSize.y - m.bottom) * s, radii: .zero,
                          color: color(.accent))
        }
    }

    private func drawClip(_ i: Int, x: Float, width w: Float, alpha: Float, origin: float2, scale s: Float, opacity: Float,
                          renderer: Graphics2D, trimmed: Bool) {
        let m = MovieTimelineMetrics.self
        let clip = self.content.clips[i]
        let a = alpha * opacity
        func color(_ c: float4, _ k: Float = 1) -> float4 { renderer.resolve(c).withAlpha(renderer.resolve(c).w * k * a) }
        let at = origin + float2(x, m.laneTop) * s
        let size = float2(w, m.laneHeight) * s
        let radii = float4(repeating: m.clipRadius * s)
        if let texture = self.posterTextures[clip.poster] {
            // Filled: the poster's middle, cut to the clip's shape.
            let px = Float(texture.pixelSize.x), py = Float(texture.pixelSize.y)
            let image = px / max(py, 1), box = w / m.laneHeight
            var uvMin = float2(0, 0), uvMax = float2(1, 1)
            if image > box {
                let u = box / image
                uvMin.x = 0.5 - u * 0.5
                uvMax.x = 0.5 + u * 0.5
            } else if image < box {
                let v = image / box
                uvMin.y = 0.5 - v * 0.5
                uvMax.y = 0.5 + v * 0.5
            }
            renderer.draw(roundedRect: at, size: size, radii: radii, color: color(.scrim, 0.6))
            renderer.draw(image: texture, at: at, size: size, uvMin: uvMin, uvMax: uvMax, tint: float4(1, 1, 1, a)) // design: an image's own colours at this opacity
        } else {
            renderer.draw(roundedRect: at, size: size, radii: radii, color: color(.accent, 0.25))
        }
        // The label's band: the number, the length, how it starts.
        // On the band's own background in light and dark, so the label reads over any poster.
        renderer.draw(roundedRect: at, size: float2(w, 20) * s, radii: float4(m.clipRadius * s, m.clipRadius * s, 0, 0),
                      color: color(.contentBackground, 0.72))
        let number = self.numberLayouts[i]
        var tx: Float = 5
        if clip.transition != "cut" {
            // Its start: a fade's ramp or a crossfade's overlap, as a small wedge.
            renderer.draw(roundedRect: at + float2(tx, 6) * s, size: float2(8, 8) * s, radii: float4(repeating: 2 * s),
                          color: color(.secondaryLabel, clip.transition == "crossfade" ? 0.6 : 1))
            tx += 12
        }
        if tx + number.size.x <= w {
            renderer.draw(textLayout: number, at: at + float2(tx, 3) * s, color: color(.label), scale: s)
            tx += number.size.x + 5
        }
        let length: TextLayout
        if trimmed {
            let text = Self.seconds(clip.duration - self.dragStart - self.dragEnd)
            if text != self.lengthTexts[i] {
                self.lengthTexts[i] = text
                self.lengthLayouts[i] = Self.line(text, Theme.current.typography.footnote)
            }
        }
        length = self.lengthLayouts[i]
        if tx + length.size.x <= w {
            renderer.draw(textLayout: length, at: at + float2(tx, 3) * s, color: color(.secondaryLabel), scale: s)
        }
        let selected = clip.id == self.selected
        renderer.draw(roundedRect: at, size: size, radii: radii, color: selected ? color(.accent) : color(.border),
                      strokeWidth: (selected ? 2 : 1) * s)
        // The trim handles.
        let hh = m.laneHeight * 0.5
        for hx in [Float(2), w - 2 - m.handleWidth] {
            renderer.draw(roundedRect: at + float2(hx, (m.laneHeight - hh) * 0.5) * s, size: float2(m.handleWidth, hh) * s,
                          radii: float4(repeating: m.handleWidth * 0.5 * s), color: selected ? color(.accent) : color(.secondaryLabel, 0.6))
        }
    }

    /// A sound's kind's colour: a clip's own sound, a line, effects, music.
    static func tint(_ kind: String) -> float4 {
        switch kind {
        case "clip": .success
        case "dialogue": .accent
        case "effects": .warning
        default: .hue(.purple)
        }
    }

    /// "0:05", "1:02:05".
    static func clock(_ t: Int) -> String {
        t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// The edit's timeline in its horizontal scroll view, kept in step with the workspace by hand (its content, zoom,
/// playhead, selection and posters each from their own property, so playing redraws only the playhead), and what it
/// reports asked of main. Placed as `movie-timeline`; the lane as `movie-timeline-lane` (x of 0 s, the lane's top,
/// the film's width, the lane's height).
@Component
public final class MovieTimelinePanel: SingleChildElement {
    let store: MoviesStore
    let ws: MovieWorkspaceModel
    public let timeline = MovieTimelineView()
    let scroll: UIElement
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private weak var uiContext: UIContext?

    public init(store: MoviesStore) {
        self.store = store
        self.ws = store.workspace
        let timeline = self.timeline
        let s = store
        self.scroll = ScrollView(.horizontal, showsIndicators: true) { timeline }
            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }) { [weak timeline] f in
                s.place("movie-timeline", f)
                guard let timeline, let context = timeline.contextIfMounted else { return }
                timeline.setMinWidth(f.z, context)
                timeline.setViewport(float2(f.x, f.x + f.z), context)
            }
            .contextMenu { [weak timeline] in MovieTimelinePanel.menu(s, timeline?.hoveredClip ?? "") }
            .help("Timeline: click a clip to select it, double-click to open it, drag it to move it, drag an edge to trim it")
        super.init()
        timeline.onSelect = { id in s.request(.selectClip(id)) }
        timeline.onOpen = { id in s.request(.openClip(id)) }
        timeline.onMove = { id, before in s.request(.moveClip(id, before)) }
        timeline.onTrim = { id, start, end in s.request(.trimClip(id, start, end)) }
        timeline.onSeek = { t in s.request(.seek(t)) }
        timeline.onOpenSound = { id in s.request(.openSound(id)) }
        timeline.onPlaced = { f in s.place("movie-timeline-lane", f) }
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(spacing: 0, items: self.slot) { _ in self.scroll }
            .frame(maxWidth: .infinity)
    }

    private static let watched = ["timeline", "zoom", "position", "selectedClip", "timelinePosters"]

    public override func onMount(_ context: UIContext) {
        self.uiContext = context
        for name in Self.watched { self.ws.__observers(named: name).add(self, token: 0) }
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        for name in Self.watched { self.ws.__observers(named: name).remove(self) }
        self.store.place("movie-timeline", nil)
        self.store.place("movie-timeline-lane", nil)
        self.uiContext = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        guard let context = self.uiContext else { return }
        let t = self.timeline
        t.setPosters(self.ws.timelinePosters, context)
        t.setContent(self.ws.timeline, context)
        t.setZoom(self.ws.zoom, context)
        t.setSelected(self.ws.selectedClip, context)
        t.setPosition(self.ws.position, context)
    }

    /// A clip's menu: open it, how it starts, reset its trims.
    static func menu(_ store: MoviesStore, _ id: String) -> [UIElement] {
        guard !id.isEmpty, let clip = store.workspace.timeline.clips.first(where: { $0.id == id }) else {
            return [MenuItem("Right-click a clip for its menu", disabled: true)]
        }
        var out: [UIElement] = [MenuItem("Open in Viewer") { store.request(.openClip(id)) }, MenuSeparator()]
        for (raw, title) in [("cut", "Cut"), ("crossfade", "Crossfade"), ("fadeFromBlack", "Fade In"), ("fadeToBlack", "Fade Out")] {
            out.append(MenuItem(title, checked: clip.transition == raw) { store.request(.setTransition(id, raw)) })
        }
        out.append(MenuSeparator())
        out.append(MenuItem("Reset Trim") { store.request(.trimClip(id, 0, 0)) })
        return out
    }
}

extension MovieTimelineView {
    /// Its window's context while it is in the tree.
    var contextIfMounted: UIContext? { self.context }
}
