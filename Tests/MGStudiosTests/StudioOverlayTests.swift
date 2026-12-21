import struct Agent.StudioActor
import struct Agent.StudioFlight
import struct Agent.StudioTrailLeg
import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The Studio agent's overlay (phase 5.10), headless: the actors' orbs, rings, captions and echoes from the bridge's
/// values, frames only while something moves or speaks, and what a frame costs while three actors fly.
@MainActor
final class StudioOverlayTests: XCTestCase {
    private func resting(_ n: Int, at p: SIMD2<Float>, ring: SIMD4<Float>? = nil, caption: String = "", state: String = "working") -> StudioOverlayActor {
        var a = StudioOverlayActor(actor: n, label: n == 0 ? "Agent" : StudioActor(n).label, size: n == 0 ? 36 : 32)
        a.position = p
        a.ring = ring
        a.ringShown = ring != nil
        a.caption = caption
        a.state = state
        return a
    }

    private func flying(_ n: Int, from: CGPoint, to: CGPoint, start: Double) -> StudioOverlayActor {
        var a = self.resting(n, at: SIMD2(Float(to.x), Float(to.y)), caption: "Typing shot \(n)'s prompt")
        let f = StudioFlight(from: from, to: to, pace: .watchable)
        a.flight = f
        a.flightStart = start
        a.trail = [StudioTrailLeg(flight: f, start: start)]
        return a
    }

    private func texts(_ h: UIHarness) -> [String] { h.all(Text.self).filter(\.mounted).map(\.text) }

    func testItShowsEachActorsCaptionAndHidesTheRestingOnes() {
        let store = StudioOverlayStore()
        store.model.actors = [
            self.resting(0, at: SIMD2(120, 90), ring: SIMD4(60, 60, 140, 36), caption: "Opening the Movies panel"),
            self.resting(1, at: SIMD2(300, 220), caption: "Mint · Waiting for the movie", state: "waiting"),
        ]
        let h = UIHarness(size: float2(640, 400)) { StudioOverlayView(store: store) }
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("Opening the Movies panel") && shown.contains("Agent"))
        XCTAssertTrue(shown.contains("Waiting for the movie") && shown.contains("Mint"), "the label says who; the caption doesn't again")
        store.model.actors[1].position = nil
        h.settle()
        XCTAssertFalse(self.texts(h).contains("Waiting for the movie"), "docked: no caption")
    }

    func testAtRestItDrawsNothing() {
        let store = StudioOverlayStore()
        store.model.actors = [self.resting(0, at: SIMD2(120, 90), ring: SIMD4(60, 60, 140, 36), caption: "Opening the Movies panel")]
        let h = UIHarness(size: float2(640, 400)) { StudioOverlayView(store: store) }
        h.settle()
        let renders = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, renders, "a resting actor with its ring draws nothing more")
    }

    func testItAnimatesOnlyWhileAnActorFlies() {
        let store = StudioOverlayStore()
        let view = StudioOverlayView(store: store)
        let h = UIHarness(size: float2(800, 500)) { view }
        h.settle()
        store.model.actors = [self.flying(1, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 700, y: 420), start: h.now)]
        h.step()
        let before = h.renders
        h.step(frames: 20)
        XCTAssertGreaterThan(h.renders - before, 15, "it draws every frame while the orb flies")
        // The flight ends (about 0.6 s) and the echoes pull in (0.35 s): then nothing more.
        h.step(frames: 90)
        let landed = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, landed, "landed: the window idles")
        XCTAssertGreaterThan(view.animatedFrames, 40)
    }

    func testTalkingTurnsTheArcThenStops() {
        let store = StudioOverlayStore()
        let h = UIHarness(size: float2(400, 300)) { StudioOverlayView(store: store) }
        var a = self.resting(0, at: SIMD2(100, 100))
        a.talkingUntil = 0.4
        store.model.actors = [a]
        h.step()
        let start = h.renders
        h.step(frames: 12)
        XCTAssertGreaterThan(h.renders - start, 8, "the arc turns while it talks")
        h.step(frames: 30)
        let renders = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, renders, "after it stops talking it rests")
    }

    /// What a frame costs while three actors fly with their echoes (Debug, headless, offscreen).
    func testAFrameWhileThreeActorsFly() {
        let store = StudioOverlayStore()
        let h = UIHarness(size: float2(1440, 900)) { StudioOverlayView(store: store) }
        h.settle()
        var actors: [StudioOverlayActor] = []
        for n in 0..<3 {
            var a = self.flying(n, from: CGPoint(x: 60, y: 60 + 200 * n), to: CGPoint(x: 1300, y: 700 - 150 * n), start: h.now)
            a.flight = StudioFlight(from: a.flight!.from, to: a.flight!.to, bend: 0.15, duration: 30)
            a.trail = [StudioTrailLeg(flight: a.flight!, start: h.now)]
            actors.append(a)
        }
        store.model.actors = actors
        h.step(frames: 10)
        let frames = 120
        let start = Date()
        h.step(frames: frames)
        let ms = Date().timeIntervalSince(start) * 1000 / Double(frames)
        print(String(format: "[studio-overlay] a frame with three actors flying: %.2f ms (update, layout and draw, offscreen)", ms))
        XCTAssertLessThan(ms, 50)
    }

    // MARK: Goldens

    func testActorsLookAsRecorded() {
        let store = StudioOverlayStore()
        let h = UIHarness(size: float2(720, 420)) { StudioOverlayView(store: store) }
        var flying = self.flying(2, from: CGPoint(x: 60, y: 360), to: CGPoint(x: 560, y: 300), start: 0)
        flying.flightStart = -0.05
        flying.trail = [StudioTrailLeg(flight: flying.flight!, start: -0.05)]
        store.model.actors = [
            self.resting(0, at: SIMD2(150, 110), ring: SIMD4(60, 60, 220, 40), caption: "Opening the Movies panel"),
            self.resting(1, at: SIMD2(420, 120), caption: "Mint · Waiting for another cost sheet", state: "waiting"),
            flying,
            self.resting(3, at: SIMD2(120, 300), state: "paused"),
        ]
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        // The fades in done (0.25 s), Ember still flying.
        h.step(frames: 18)
        assertSnapshot(h.snapshot(), named: "studio-overlay-light", testCase: self)
        h.context.setTheme(.dark)
        h.step()
        assertSnapshot(h.snapshot(), named: "studio-overlay-dark", testCase: self)
    }
}
