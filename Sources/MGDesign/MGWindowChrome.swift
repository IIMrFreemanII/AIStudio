import AppKit
import SwiftUI

// The design system's Window: the system's traffic lights in the leading 78 pt and the app's own bar beside them,
// either "unified" (52 tall, the toolbar in the title row) or "title" (32 tall, the title centred).

package enum MGWindowBar {
    case unified, title
    package var height: CGFloat { self == .unified ? 52 : 32 }
}

/// Configures the hosting window once it exists: no system title, a transparent title bar the content runs under, and
/// the traffic lights centred in the bar. (The main and Models windows also use SwiftUI's hidden title bar style, which
/// lets the bar's own controls take clicks in the title row.)
private struct MGWindowConfigurator: NSViewRepresentable {
    let bar: MGWindowBar

    final class ConfigView: NSView {
        var bar: MGWindowBar = .unified
        private var observers: [NSObjectProtocol] = []
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            configure()
            guard let w = window else { return }
            for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didBecomeKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.placeLights() }
                })
            }
        }
        override func layout() { super.layout(); placeLights() }

        func configure() {
            guard let w = window else { return }
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.styleMask.insert(.fullSizeContentView)
            w.isMovableByWindowBackground = false
            // No toolbar: its views would sit over the bar and take its clicks. The lights are moved instead.
            w.toolbar = nil
            w.titlebarSeparatorStyle = .none
            placeLights()
        }

        /// Centres the traffic lights in the bar: from 20 pt, 20 apart (12 pt lights 8 apart, the design system's Window).
        func placeLights() {
            guard let w = window, !w.styleMask.contains(.fullScreen),
                  let close = w.standardWindowButton(.closeButton), let titlebar = close.superview else { return }
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { w.standardWindowButton($0) }
            // Grow the title bar's container to the bar's height so the lights sit inside it.
            if let container = titlebar.superview {
                var f = container.frame
                let height = bar.height
                if abs(f.height - height) > 0.5 {
                    f.size.height = height
                    f.origin.y = w.frame.height - height
                    container.frame = f
                }
            }
            for (i, b) in buttons.enumerated() {
                let y = (titlebar.frame.height - b.frame.height) / 2
                let x = 20 + CGFloat(i) * 20 - (b.frame.width - 12) / 2
                if abs(b.frame.origin.x - x) > 0.5 || abs(b.frame.origin.y - y) > 0.5 { b.setFrameOrigin(NSPoint(x: x, y: y)) }
            }
        }
    }

    func makeNSView(context: Context) -> ConfigView {
        let v = ConfigView()
        v.bar = bar
        return v
    }

    func updateNSView(_ v: ConfigView, context: Context) {
        v.bar = bar
        v.configure()
    }
}

/// Empty bar space: drags the window, and a double-click zooms or minimises it as System Settings says.
private struct MGWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with e: NSEvent) {
            if e.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize" { // defaults: the system's setting, in the global domain
                case "Minimize": window?.performMiniaturize(nil)
                case "None": break
                default: window?.performZoom(nil)
                }
            } else {
                window?.performDrag(with: e)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ v: DragView, context: Context) {}
}

/// The window's own bar on the bar tint with a hairline under it. `leading` sits after the traffic lights.
package struct MGTitleBar<Leading: View, Trailing: View>: View {
    package let bar: MGWindowBar
    package var title: String
    package var subtitle: String? = nil
    @ViewBuilder package var leading: Leading
    @ViewBuilder package var trailing: Trailing

    package init(bar: MGWindowBar, title: String, subtitle: String? = nil, @ViewBuilder leading: () -> Leading,
                 @ViewBuilder trailing: () -> Trailing) {
        self.bar = bar; self.title = title; self.subtitle = subtitle
        self.leading = leading(); self.trailing = trailing()
    }

    package var body: some View {
        ZStack {
            MGWindowDragArea()
            if bar == .title {
                Text(title).font(.mgHeadline).lineLimit(1).padding(.horizontal, 78).allowsHitTesting(false)
            } else {
                HStack(spacing: 8) {
                    leading
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).font(.mgHeadline).lineLimit(1).truncationMode(.middle)
                        if let subtitle {
                            Text(subtitle).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                        }
                    }
                    .allowsHitTesting(false)
                    .layoutPriority(-1)
                    Spacer(minLength: 12).allowsHitTesting(false)
                    trailing
                }
                .padding(.leading, 86)
                .padding(.trailing, 12)
            }
        }
        .frame(height: bar.height)
        .frame(maxWidth: .infinity)
        .mgChrome(MG.barTint, material: .titlebar)
        .overlay(alignment: .bottom) { MGDivider() }
        .background(MGWindowConfigurator(bar: bar).frame(width: 0, height: 0))
    }
}

extension MGTitleBar where Leading == EmptyView, Trailing == EmptyView {
    /// A plain title bar (Settings, Models).
    package init(title: String) {
        self.init(bar: .title, title: title, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

extension View {
    /// Puts the design system's title bar over this window's content (the content no longer sits under the lights).
    package func mgWindow(_ title: String) -> some View {
        VStack(spacing: 0) {
            MGTitleBar(title: title)
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// A 6 pt grab strip on a column's edge that resizes it; the cursor turns into the resize arrows over it.
///
/// The cursor is a pointer style (the system tracks it), not NSCursor push/pop on hover: a missed hover exit (the panel
/// closing under the pointer, a quick move) left the arrows stuck or popped the wrong cursor, and views underneath
/// with their own cursor (text, web pages) took it back. While dragging, the arrows stay even off the strip.
package struct MGResizeHandle: View {
    @Binding package var width: Double
    package let range: ClosedRange<Double>
    /// The column is on the trailing side, so dragging left makes it wider.
    package var trailingColumn = true
    package init(width: Binding<Double>, range: ClosedRange<Double>, trailingColumn: Bool = true) {
        _width = width; self.range = range; self.trailingColumn = trailingColumn
    }
    @State private var start: Double?

    package var body: some View {
        Color.clear
            .frame(width: 6)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    NSCursor.columnResize.set()
                    if start == nil { start = width }
                    let d = Double(v.translation.width) * (trailingColumn ? -1 : 1)
                    width = min(max(start! + d, range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil })
    }
}

/// A horizontal divider that resizes the pane above it (a list over a preview): a hairline with a 7 pt grab area. Its
/// cursor works as `MGResizeHandle`'s.
package struct MGRowResizeHandle: View {
    @Binding package var height: Double
    package let range: ClosedRange<Double>
    package init(height: Binding<Double>, range: ClosedRange<Double>) { _height = height; self.range = range }
    @State private var start: Double?

    package var body: some View {
        Rectangle().fill(MG.separator).frame(height: 1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .pointerStyle(.rowResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    NSCursor.rowResize.set()
                    if start == nil { start = min(max(height, range.lowerBound), range.upperBound) }
                    height = min(max(start! + Double(v.translation.height), range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil })
    }
}
