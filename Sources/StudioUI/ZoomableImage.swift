import AppKit
import MGDesign
import SwiftUI

/// Zoom and pan of an image shown fitted in a box. `zoom` 1 is fitted; `fit` is the fitted size's points per image
/// pixel, so the true scale is `zoom * fit` (1 = actual size, an image pixel per point).
package struct ImageZoom: Equatable {
    var zoom: CGFloat = 1
    /// From the centre, in points.
    var offset: CGSize = .zero
    var fit: CGFloat = 1

    /// The true scale in percent: 100 is actual size.
    package var percent: Int { Int((zoom * fit * 100).rounded()) }
    package var isFitted: Bool { zoom == 1 && offset == .zero }

    package init(zoom: CGFloat = 1, offset: CGSize = .zero, fit: CGFloat = 1) {
        self.zoom = zoom; self.offset = offset; self.fit = fit
    }

    /// From a quarter of the fitted size to 16× actual size (or 8× the fitted size, for a small image).
    var zoomRange: ClosedRange<CGFloat> { 0.25...max(8, 16 / max(fit, 0.001)) }

    /// Zooms to `newZoom`, keeping the point under `anchor` (from the centre, in points) where it is. Back at the
    /// fitted size or smaller, the image is centred again.
    mutating func set(_ newZoom: CGFloat, anchor: CGPoint = .zero) {
        let z = min(max(newZoom, zoomRange.lowerBound), zoomRange.upperBound)
        if z <= 1 {
            offset = .zero
        } else {
            offset = CGSize(width: anchor.x - (anchor.x - offset.width) * z / zoom,
                            height: anchor.y - (anchor.y - offset.height) * z / zoom)
        }
        zoom = z
    }

    /// A step in or out (⌘+ / ⌘−, the buttons): ×1.25, landing on actual size when it passes it.
    package mutating func step(_ direction: Int, anchor: CGPoint = .zero) {
        var next = zoom * (direction > 0 ? 1.25 : 0.8)
        let actual = 1 / fit
        if (zoom - actual) * (next - actual) < 0 { next = actual }
        set(next, anchor: anchor)
    }

    /// Moves the image by `d` at any zoom (fitted too), keeping at least `keep` points of it inside `box`.
    mutating func pan(by d: CGSize, box: CGSize, fitted: CGSize, keep: CGFloat = 60) {
        let lx = max(0, (box.width + fitted.width * zoom) / 2 - keep)
        let ly = max(0, (box.height + fitted.height * zoom) / 2 - keep)
        offset = CGSize(width: min(max(offset.width + d.width, -lx), lx),
                        height: min(max(offset.height + d.height, -ly), ly))
    }

    package mutating func fitToBox() { zoom = 1; offset = .zero }
    package mutating func actualSize(anchor: CGPoint = .zero) { set(1 / fit, anchor: anchor) }
}

/// An image fitted to the space that zooms and pans:
/// - pinch, ⌘-scroll or a mouse's scroll wheel zooms around the pointer; two-finger scroll or a drag pans;
/// - double-click toggles between fitted and 2× (actual size for a small image) at the pointer; F fits it again;
/// - a click outside the image calls `onBackgroundTap`.
package struct ZoomableImage: View {
    let image: CGImage
    @Binding var state: ImageZoom
    var padding: CGFloat = 24
    /// Fitted, a small image is blown up to fill the box (false: it stays at its actual size at most).
    var upscale = true
    /// A drop shadow under the image (for a dark backdrop).
    var shadow = true
    var onBackgroundTap: () -> Void = {}

    package init(image: CGImage, state: Binding<ImageZoom>, padding: CGFloat = 24, upscale: Bool = true, shadow: Bool = true,
                 onBackgroundTap: @escaping () -> Void = {}) {
        self.image = image; self._state = state; self.padding = padding; self.upscale = upscale; self.shadow = shadow
        self.onBackgroundTap = onBackgroundTap
    }

    /// Places scroll events over the image (SwiftUI's hover only knows the pointer once it moves, so a scroll right
    /// after the viewer opened was ignored).
    @State private var probe = ScrollProbe()
    @State private var pinchStart: ImageZoom?
    @State private var dragStart: CGSize?
    @State private var monitor: Any?
    /// The view's size and the fitted image's, for the scroll monitor's pan limits.
    @State private var box: CGSize = .zero
    @State private var fittedSize: CGSize = .zero

    package var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let boxFit = min(max(1, size.width - 2 * padding) / CGFloat(image.width),
                             max(1, size.height - 2 * padding) / CGFloat(image.height))
            let fit = upscale ? boxFit : min(boxFit, 1)
            let fitted = CGSize(width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
            let fromCentre = { (p: CGPoint) in CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2) }
            ZStack {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(state.zoom * fit > 2 ? .none : .high)  // crisp pixels when magnified
                    .frame(width: fitted.width, height: fitted.height)
                    .shadow(color: .black.opacity(shadow ? 0.35 : 0), radius: 12, y: 4)
                    .scaleEffect(state.zoom)
                    .offset(state.offset)
            }
            .frame(width: size.width, height: size.height)
            .background(ScrollProbeView(probe: probe))
            .background(FocusKeyArea {
                withAnimation(.easeOut(duration: 0.15)) { state.fitToBox() }
                return true
            })
            .contentShape(Rectangle())
            .gesture(MagnifyGesture()
                .onChanged { v in
                    if pinchStart == nil { pinchStart = state }
                    var s = pinchStart!
                    s.set(pinchStart!.zoom * v.magnification, anchor: fromCentre(v.startLocation))
                    state = s
                }
                .onEnded { _ in pinchStart = nil })
            .simultaneousGesture(DragGesture(minimumDistance: 3)
                .onChanged { v in
                    if dragStart == nil { dragStart = state.offset }
                    state.offset = dragStart!
                    state.pan(by: v.translation, box: size, fitted: fitted)
                }
                .onEnded { _ in dragStart = nil })
            .onTapGesture(count: 2) { p in
                withAnimation(.easeOut(duration: 0.15)) {
                    if state.isFitted { state.set(max(2, 1 / fit), anchor: fromCentre(p)) } else { state.fitToBox() }
                }
            }
            .onTapGesture { p in
                let shown = CGRect(x: state.offset.width - fitted.width * state.zoom / 2,
                                   y: state.offset.height - fitted.height * state.zoom / 2,
                                   width: fitted.width * state.zoom, height: fitted.height * state.zoom)
                if !shown.contains(fromCentre(p)) { onBackgroundTap() }
            }
            .onChange(of: fit, initial: true) { _, f in state.fit = f }
            .onChange(of: size, initial: true) { _, s in box = s }
            .onChange(of: fitted, initial: true) { _, f in fittedSize = f }
        }
        .onAppear(perform: installScrollMonitor)
        .onDisappear(perform: removeScrollMonitor)
    }

    // MARK: scroll wheel

    /// SwiftUI has no scroll-wheel gesture on macOS. A mouse's wheel (or ⌘ with any scroll) zooms around the pointer,
    /// like the graph's ⌘-scroll; a trackpad's two-finger scroll moves the image, fitted or magnified.
    func installScrollMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let at = probe.point(of: event) else { return event }
            if !event.hasPreciseScrollingDeltas || event.modifierFlags.contains(.command) {
                let k: CGFloat = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
                state.set(state.zoom * exp(event.scrollingDeltaY * k), anchor: at)
            } else {
                state.pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), box: box, fitted: fittedSize)
            }
            return nil
        }
    }

    func removeScrollMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The AppKit view behind a `ZoomableImage`, so its scroll monitor can tell whether an event is over the image and
/// where, from the event itself.
final class ScrollProbe {
    weak var view: NSView?

    /// The event's position from the view's centre (y down, like SwiftUI), or nil when it isn't over the view.
    func point(of event: NSEvent) -> CGPoint? {
        guard let view, let window = view.window, event.window === window else { return nil }
        let p = view.convert(event.locationInWindow, from: nil)
        guard view.bounds.contains(p) else { return nil }
        let y = view.isFlipped ? p.y - view.bounds.midY : view.bounds.midY - p.y
        return CGPoint(x: p.x - view.bounds.midX, y: y)
    }
}

private struct ScrollProbeView: NSViewRepresentable {
    let probe: ScrollProbe

    /// Never takes a click: the image's gestures get them.
    final class PassThrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let v = PassThrough()
        probe.view = v
        return v
    }

    func updateNSView(_ v: NSView, context: Context) { probe.view = v }
}
