import struct Agent.StudioFlight
import struct Agent.StudioTrailLeg
import enum Agent.StudioTrail
import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// The Studio agent's overlay drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.10): over the whole
// display, in a borderless, click-through panel (`WindowChrome.transparent`), each actor's orb, the ring on the control
// it acts on, its caption and its ghost echoes, and the architect's handoff sparkle. The agent's bridge writes where
// each actor is and where it flies (`StudioFlight`, the same curve as before); the tree works out the frame's points
// from them while anything moves or speaks, and draws nothing otherwise.
//
// Departure (as in 4.7): the orb is the library's glass in a disc, rimmed in the actor's colour, with an animated arc
// that turns while it flies or talks — not the SwiftUI orb's shader (`StudioOrb.metal`), which the design canvas has
// no board for and the library has no custom-shader element to draw.

/// One actor on the overlay, as the agent's bridge writes it. Points are the overlay's (top left of the display);
/// times are `CACurrentMediaTime`'s, the tree's clock.
public struct StudioOverlayActor: Equatable, Sendable {
    public var actor: Int
    /// "Agent", "Mint"…: its caption's label.
    public var label: String
    public var size: Float
    /// Where it rests (nil: not shown).
    public var position: SIMD2<Float>?
    /// The flight it is on, and when it began.
    public var flight: StudioFlight?
    public var flightStart: Double = 0
    /// Its last flights, which its echoes follow (starts in the same clock).
    public var trail: [StudioTrailLeg] = []
    /// It drifts about its spot when resting with nothing to point at.
    public var drifts: Bool = false
    /// The ring on the control it acts on (x, y, width, height), and whether it shows.
    public var ring: SIMD4<Float>?
    public var ringShown: Bool = false
    public var caption: String = ""
    /// "idle", "working", "waiting", "paused", "done", "failed".
    public var state: String = "idle"
    /// Its model is writing until then: the arc turns.
    public var talkingUntil: Double = 0

    public init(actor: Int, label: String, size: Float) {
        self.actor = actor
        self.label = label
        self.size = size
    }

    /// Where the orb's centre is at `now`.
    public func point(at now: Double) -> SIMD2<Float>? {
        if let flight, now - self.flightStart < flight.duration {
            let p = flight.point(at: now - self.flightStart)
            return SIMD2(Float(p.x), Float(p.y))
        }
        guard let p = self.position else { return nil }
        guard self.drifts, !self.ringShown else { return p }
        let d = StudioFlight.drift(actor: self.actor, time: now)
        return p + SIMD2(Float(d.dx), Float(d.dy))
    }

    public func isFlying(at now: Double) -> Bool { self.flight.map { now - self.flightStart < $0.duration } ?? false }

    /// Anything of it moves at `now`: flying, its echoes pulling in, drifting, or talking.
    public func moves(at now: Double) -> Bool {
        guard self.position != nil else { return false }
        return self.isFlying(at: now) || StudioTrail.isActive(self.trail, now: now) || (self.drifts && !self.ringShown) || now < self.talkingUntil
    }
}

/// The architect's sparkle flying to a new worker.
public struct StudioOverlayHandoff: Equatable, Sendable {
    public var flight: StudioFlight
    public var start: Double

    public init(flight: StudioFlight, start: Double) {
        self.flight = flight
        self.start = start
    }
}

/// What the overlay shows.
@Model
public final class StudioOverlayModel {
    public var actors: [StudioOverlayActor] = []
    public var handoff: StudioOverlayHandoff?

    public init() {}
}

/// The overlay's state. Thread-safe: the overlay's tree reads it on its thread.
public final class StudioOverlayStore: @unchecked Sendable {
    public static let shared = StudioOverlayStore()
    public let model = StudioOverlayModel()
    public init() {}
}

/// The overlay's sizes.
public enum StudioOverlayMetrics {
    public static let ringWidth: Float = 2
    public static let arcWidth: Float = 2
    /// How far outside the orb's rim the arc runs.
    public static let arcInset: Float = 4
    /// The part of the arc's circle drawn.
    public static let arcLength: Float = 0.28
    /// Degrees a second the arc turns.
    public static let arcSpeed: Float = 360
    public static let captionMaxWidth: Float = 320
    public static let sparkle: Float = 12
    /// Seconds a ring or orb fades in or out.
    public static let fade: Float = 0.25
}

/// One actor's elements: its ring, echoes, orb with its arc, and caption, each under an effect the frame moves.
final class StudioActorLayer {
    let actor: Int
    let size: Float
    let ring = SlotEffect()
    let caption = SlotEffect()
    let orb: EffectElement
    let arc: Circle
    let echoes: [EffectElement]
    var shownRing: SIMD4<Float>?
    var shownCaption: String?
    var ringShown = false
    var orbShown = false
    var angle: Float = 0

    init(actor: Int, size: Float) {
        self.actor = actor
        self.size = size
        let color = StudioActorStyle.color(actor)
        // The arc runs just outside the rim, in a canvas a little bigger than the disc.
        let outer = size + 2 * StudioOverlayMetrics.arcInset
        let arc = Circle(center: float2(outer / 2, outer / 2), radius: size / 2 + StudioOverlayMetrics.arcInset / 2)
            .stroke(color, lineWidth: StudioOverlayMetrics.arcWidth).trim(from: 0, to: StudioOverlayMetrics.arcLength)
        self.arc = arc
        let disc = ZStack {
            VectorCanvas(width: outer, height: outer) { arc }
            ZStack {
                Rectangle(.clear).frame(width: size, height: size).glass(.floatingPanel, in: .circle)
                Rectangle(color).frame(width: size * 0.34, height: size * 0.34).clipShape(.circle)
            }
            .frame(width: size, height: size)
            .border(color, width: 1.5, in: .circle)
            .shadow(color: .shadow, radius: 3, y: 1)
        }
        .frame(width: outer, height: outer)
        self.orb = disc.offset(x: 0, y: 0)
        self.orb.opacity = 0
        self.echoes = (1...StudioTrail.count).map { n in
            let u = Float(n) / Float(StudioTrail.count)
            let side = size * (1 - 0.35 * u)
            let echo = Rectangle(.clear).frame(width: side, height: side).glass(.floatingPanel, in: .circle)
                .border(color.withAlpha(0.6), width: 1, in: .circle)
                .offset(x: 0, y: 0)
            echo.opacity = 0
            return echo
        }
        self.ring.effect.opacity = 0
    }

    var elements: [UIElement] { [self.ring.effect] + self.echoes + [self.orb, self.caption.effect] }

    /// What changes on events: the ring's size and place, the caption's text, fading in and out.
    func configure(_ a: StudioOverlayActor, _ context: UIContext?) {
        let color = StudioActorStyle.color(a.actor)
        if a.ring != self.shownRing, let ring = a.ring {
            self.shownRing = ring
            let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
            self.ring.slot.set([
                Rectangle(.clear).frame(width: ring.z, height: ring.w)
                    .background(color.withAlpha(0.06), in: shape)
                    .border(color, width: StudioOverlayMetrics.ringWidth, in: shape)
                    .shadow(color: color.withAlpha(0.8), radius: 6),
            ], context)
            if let context { self.ring.effect.setOffset(float2(ring.x, ring.y), context) } else { self.ring.effect.offset = float2(ring.x, ring.y) }
        }
        let ringOn = a.ringShown && a.ring != nil && a.position != nil
        if ringOn != self.ringShown {
            self.ringShown = ringOn
            if let context { self.ring.effect.setOpacity(ringOn ? 1 : 0, context, animation: .easeOut(StudioOverlayMetrics.fade)) }
            else { self.ring.effect.opacity = ringOn ? 1 : 0 }
        }
        let caption = a.position == nil ? "" : a.caption
        if caption != self.shownCaption {
            self.shownCaption = caption
            if caption.isEmpty {
                self.caption.slot.set([], context)
            } else {
                // The label says who; the caption needn't say it again ("Mint · Waiting…").
                let worker = a.label + " · "
                let text = caption.hasPrefix(worker) ? String(caption.dropFirst(worker.count)) : caption
                let shape = UIShape.rect(cornerRadius: Theme.current.radii.lg)
                self.caption.slot.set([
                    HStack(spacing: 5) {
                        Text(a.label).font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(.accentForeground)
                            .padding(Inset(vertical: 1, horizontal: 5))
                            .background(color, in: .capsule)
                        Text(text).font(ChatUI.footnote).foregroundColor(.label).lineLimit(2)
                            .frame(maxWidth: StudioOverlayMetrics.captionMaxWidth, alignment: .leading)
                    }
                    .padding(Inset(vertical: 5, horizontal: 8))
                    .glass(.floatingPanel, in: shape)
                    .border(.border, width: 0.5, in: shape)
                    .fixedSize(),
                ], context)
            }
        }
        let paused = a.state == "paused"
        let orbOn = a.position != nil
        if orbOn != self.orbShown || paused {
            self.orbShown = orbOn
            let target: Float = orbOn ? (paused ? 0.5 : 1) : 0
            if let context { self.orb.setOpacity(target, context, animation: .easeOut(StudioOverlayMetrics.fade)) } else { self.orb.opacity = target }
        }
    }

    /// Where everything is at `now` (a frame while it moves, and once after each change).
    func place(_ a: StudioOverlayActor, at now: Double, dt: Float, _ context: UIContext) {
        guard let p = a.point(at: now) else {
            for e in self.echoes where e.opacity != 0 { e.setOpacity(0, context) }
            return
        }
        let r = self.size / 2
        let outer = r + StudioOverlayMetrics.arcInset
        let at = float2(p.x - outer, p.y - outer)
        if self.orb.offset != at { self.orb.setOffset(at, context) }
        let captionAt = float2(p.x + r + 6, p.y - r + 16)
        if self.caption.effect.offset != captionAt { self.caption.effect.setOffset(captionAt, context) }
        // The arc turns while it flies or talks.
        if a.isFlying(at: now) || now < a.talkingUntil {
            self.angle = (self.angle + StudioOverlayMetrics.arcSpeed * dt).truncatingRemainder(dividingBy: 360)
            self.arc.setRotation(self.angle, context)
        }
        // The echoes: where the trail puts them, offset by the drift after landing.
        var offset = CGVector(dx: 0, dy: 0)
        if !a.isFlying(at: now), let last = a.trail.last {
            offset = CGVector(dx: CGFloat(p.x) - last.flight.to.x, dy: CGFloat(p.y) - last.flight.to.y)
        }
        // Echo n (1 the front, `count` the back) is drawn by `echoes[n - 1]`, sized for it; `band` says which it is.
        var placed = 0
        for echo in StudioTrail.echoes(a.trail, now: now, offset: offset) {
            let n = Int((echo.band * Double(StudioTrail.count - 1)).rounded()) + 1
            guard n >= 1, n <= self.echoes.count else { continue }
            let e = self.echoes[n - 1]
            let side = self.size * (1 - 0.35 * Float(n) / Float(StudioTrail.count))
            e.setOffset(float2(Float(echo.point.x) - side / 2, Float(echo.point.y) - side / 2), context)
            e.setOpacity(Float(echo.opacity), context)
            placed |= 1 << n
        }
        for (i, e) in self.echoes.enumerated() where placed & (1 << (i + 1)) == 0 && e.opacity != 0 { e.setOpacity(0, context) }
    }
}

/// A slot under an effect: what is in it changes on events, where it is per frame.
final class SlotEffect {
    let slot = ChatSlot()
    let effect: EffectElement

    init() { self.effect = self.slot.offset(x: 0, y: 0) }
}

/// The whole overlay: every actor's layer, and the handoff sparkle. Hand-built; it asks for frames only while
/// something moves, and draws nothing at rest.
public final class StudioOverlayView: SingleChildElement, UIFrameObserver {
    let store: StudioOverlayStore
    private let stack = ZStack(alignment: .topLeading)
    private var layers: [Int: StudioActorLayer] = [:]
    private let sparkle: EffectElement
    private var shown: [StudioOverlayActor] = []
    private weak var context: UIContext?
    private var lastFrame: Double = 0
    /// Frames drawn while something moved (for the perf check).
    public private(set) var animatedFrames = 0

    public init(store: StudioOverlayStore = .shared) {
        self.store = store
        let s = StudioOverlayMetrics.sparkle
        self.sparkle = Rectangle(.accent).frame(width: s, height: s).clipShape(.circle).shadow(color: .accent.withAlpha(0.8), radius: 4)
            .offset(x: 0, y: 0)
        self.sparkle.opacity = 0
        super.init()
        self.stack.children = [Rectangle(.clear).frame(maxWidth: .infinity, maxHeight: .infinity), self.sparkle]
        self.child = self.stack.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).allowsHitTesting(false)
        self.refresh(nil)
    }

    public override func mount(_ context: UIContext) {
        self.context = context
        self.store.model.__observers(named: "*").add(self, token: 0)
        context.addFrameObserver(self)
    }

    public override func onMount(_ context: UIContext) {
        self.refresh(context)
        context.requestFrame()
    }

    public override func unmount(_ context: UIContext) {
        self.store.model.__observers(named: "*").remove(self)
        context.removeFrameObserver(self)
        self.context = nil
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
        // A change may start a flight: the next frame places it, and asks for more while it moves.
        context.requestFrame()
    }

    /// The layers the actors need (made once per actor), and what changes on events.
    private func refresh(_ context: UIContext?) {
        let actors = self.store.model.actors
        var added = false
        for a in actors where self.layers[a.actor] == nil {
            self.layers[a.actor] = StudioActorLayer(actor: a.actor, size: a.size)
            added = true
        }
        if added {
            let ordered = self.layers.keys.sorted().compactMap { self.layers[$0] }
            let children: [UIElement] = [Rectangle(.clear).frame(maxWidth: .infinity, maxHeight: .infinity)]
                + ordered.flatMap(\.elements) + [self.sparkle]
            if let context { self.stack.replaceChildren(children, context) } else { self.stack.children = children }
        }
        for a in actors { self.layers[a.actor]?.configure(a, context) }
        self.shown = actors
    }

    public func frameDidUpdate(_ input: Input, _ context: UIContext) {
        let now = context.clock()
        let dt = Float(min(max(now - self.lastFrame, 0), 0.1))
        self.lastFrame = now
        var moving = false
        for a in self.shown {
            guard let layer = self.layers[a.actor] else { continue }
            layer.place(a, at: now, dt: dt, context)
            if a.moves(at: now) { moving = true }
        }
        if let h = self.store.model.handoff, now - h.start < h.flight.duration {
            let p = h.flight.point(at: now - h.start)
            let s = StudioOverlayMetrics.sparkle / 2
            self.sparkle.setOffset(float2(Float(p.x) - s, Float(p.y) - s), context)
            if self.sparkle.opacity != 1 { self.sparkle.setOpacity(1, context) }
            moving = true
        } else if self.sparkle.opacity != 0 {
            self.sparkle.setOpacity(0, context)
        }
        if moving {
            self.animatedFrames += 1
            context.requestFrame()
        }
    }
}
