import AIStudioAppCore
import Agent
import AppKit
import Foundation
import MetalGraphicsLib
import MGStudios
import Observation
import QuartzCore

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// A see-through window over the whole display the main window is on, where the Studio agent's actors fly: their
/// orbs, the rings on the controls they act on, and their captions, drawn by one MetalGraphics tree (MGStudios'
/// `StudioOverlayView`, `WindowChrome.transparent`). It sits above the Studio panel, never takes a click, and hides
/// while another app is in front (the work goes on). The tree draws only while an actor moves or speaks.
package final class StudioOverlayWindow: NSPanel {
    private weak var controller: StudioController?
    private var content: RetainedWindowContent?

    @MainActor
    init(controller: StudioController) {
        self.controller = controller
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        animationBehavior = .none
        // Above the floating Studio panel, so icons can fly over it.
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let content = RetainedWindowContent(sceneID: "studio-overlay", chrome: .transparent) { _ in StudioOverlayView(store: .shared) }
        self.content = content
        contentView = content.view
        StudioOverlayBridge.ensure(controller)
    }

    package override var canBecomeKey: Bool { false }
    package override var canBecomeMain: Bool { false }

    /// Covers `frame` (the main window's display, without the menu bar and Dock).
    @MainActor
    func cover(_ frame: CGRect, appearance: NSAppearance) {
        self.appearance = appearance
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible, NSApp.isActive { orderFront(nil) }
    }
}

/// Keeps the overlay's tree (MGStudios' `StudioOverlayStore`) in step with the agent's actors, on main: where each
/// rests, the flight it is on and its last flights (for the echoes), its ring and caption, its state, and the
/// handoff sparkle. Times move from the agent's `Date`s to the tree's clock (`CACurrentMediaTime`).
@MainActor
final class StudioOverlayBridge {
    static var current: StudioOverlayBridge?
    private weak var studio: StudioController?
    let store: StudioOverlayStore
    private var pending = false

    @discardableResult static func ensure(_ studio: StudioController?) -> StudioOverlayBridge? {
        if let current { return current }
        guard let studio else { return nil }
        let bridge = StudioOverlayBridge(studio: studio)
        current = bridge
        bridge.mirror()
        return bridge
    }

    init(studio: StudioController, store: StudioOverlayStore = .shared) {
        self.studio = studio
        self.store = store
    }

    private func scheduleMirror() {
        guard !self.pending else { return }
        self.pending = true
        DispatchQueue.main.async {
            self.pending = false
            self.mirror()
        }
    }

    func mirror() {
        guard let studio else { return }
        let (actors, handoff) = withObservationTracking { () -> ([StudioOverlayActor], StudioOverlayHandoff?) in
            let media = CACurrentMediaTime()
            let date = Date()
            func clock(_ d: Date) -> Double { media - date.timeIntervalSince(d) }
            func clock(reference t: Double) -> Double { media - (date.timeIntervalSinceReferenceDate - t) }
            let paused = studio.gate.isPaused
            let actors = studio.cursors.map { c -> StudioOverlayActor in
                var a = StudioOverlayActor(actor: c.actor.number, label: c.actor.isArchitect ? "Agent" : c.actor.label,
                                           size: c.actor.isArchitect ? 36 : 32)
                a.position = c.position.map { SIMD2(Float($0.x), Float($0.y)) }
                a.flight = c.flight
                a.flightStart = clock(c.flightStart)
                a.trail = c.trail.map { StudioTrailLeg(flight: $0.flight, start: clock(reference: $0.start)) }
                a.drifts = studio.motions(c).contains(.drift)
                a.ring = c.ring.map { SIMD4(Float($0.minX), Float($0.minY), Float($0.width), Float($0.height)) }
                a.ringShown = c.ringShown
                a.caption = c.caption ?? ""
                a.state = paused && c.state != .idle ? "paused" : c.waiting != nil ? "waiting" : c.state.rawValue
                a.talkingUntil = clock(c.talkingUntil)
                return a
            }
            let handoff = studio.handoff.map { h in
                StudioOverlayHandoff(flight: StudioController.handoffFlight(h), start: clock(h.at))
            }
            return (actors, handoff)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        let m = self.store.model
        // Times are rewritten each pass (the clocks drift by microseconds): write only what moved by more.
        if !Self.same(m.actors, actors) { m.actors = actors }
        if m.handoff.map({ h in handoff.map { abs($0.start - h.start) < 0.01 && $0.flight == h.flight } ?? false }) != true {
            if m.handoff != nil || handoff != nil { m.handoff = handoff }
        }
    }

    /// The same actors, times within 10 ms.
    private static func same(_ a: [StudioOverlayActor], _ b: [StudioOverlayActor]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            var x2 = x
            x2.flightStart = y.flightStart
            x2.talkingUntil = y.talkingUntil
            x2.trail = y.trail
            guard x2 == y, abs(x.flightStart - y.flightStart) < 0.01, abs(x.talkingUntil - y.talkingUntil) < 0.01,
                  x.trail.count == y.trail.count,
                  zip(x.trail, y.trail).allSatisfy({ $0.flight == $1.flight && abs($0.start - $1.start) < 0.01 }) else { return false }
        }
        return true
    }
}

extension StudioController {
    /// The handoff sparkle's flight (the overlay draws it for half a second).
    static func handoffFlight(_ h: (from: CGPoint, to: CGPoint, at: Date)) -> StudioFlight {
        StudioFlight(from: h.from, to: h.to, bend: 0.25, duration: 0.5)
    }
}
