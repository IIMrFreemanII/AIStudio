import AppKit
import AIStudioLibrary
import SwiftUI

// Floating surfaces: menus, pop-ups, tooltips and popovers live in borderless child panels, so they can reach past
// the view (and the window) the way the system's do, and are drawn entirely by the design system.

/// A borderless, non-activating panel holding one floating surface. Its content draws the glass and the shadow; the
/// panel is `margin` larger than the surface on every side so the shadow isn't clipped.
package final class MGFloatingPanel: NSPanel {
    package static let margin: CGFloat = 32

    package init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovable = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    }

    package override var canBecomeKey: Bool { false }
    package override var canBecomeMain: Bool { false }

    /// The surface's frame on screen (the panel without its margin).
    package var surfaceFrame: CGRect { frame.insetBy(dx: Self.margin, dy: Self.margin) }

    /// Shows `content` with its surface at `surface` (screen coordinates), over `parent`.
    package func show<Content: View>(_ content: Content, surface: CGRect, parent: NSWindow?, interactive: Bool = true) {
        let root = content
            .padding(Self.margin)
            .frame(width: surface.width + Self.margin * 2, height: surface.height + Self.margin * 2)
            .environment(\.mgGlassBlending, .behindWindow)
            .mgRoot()
        if let host = contentView as? MGFirstMouseHostingView {
            host.rootView = AnyView(root)
        } else {
            let host = MGFirstMouseHostingView(rootView: AnyView(root))
            host.sizingOptions = []
            contentView = host
        }
        appearance = parent?.effectiveAppearance
        ignoresMouseEvents = !interactive
        setFrame(surface.insetBy(dx: -Self.margin, dy: -Self.margin), display: true)
        if let parent, parent != self.parent {
            self.parent?.removeChildWindow(self)
            parent.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }

    package func hide() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

/// Panels never become key, so their content takes the first click instead of waiting for one to activate it.
package final class MGFirstMouseHostingView: NSHostingView<AnyView> {
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Where a floating surface is anchored: a view's frame on screen, read through a tiny AppKit view behind it.
@MainActor
package final class MGScreenAnchor {
    fileprivate weak var view: NSView?
    /// For a target drawn by MetalGraphics, which has no view of its own: its screen frame and window, asked each time.
    private var frameProvider: (() -> CGRect?)?
    private var windowProvider: (() -> NSWindow?)?

    package init() {}

    package init(frame: @escaping () -> CGRect?, window: @escaping () -> NSWindow?) {
        self.frameProvider = frame
        self.windowProvider = window
    }

    package var window: NSWindow? { windowProvider?() ?? view?.window }

    /// The anchor view's frame in screen coordinates.
    package var screenFrame: CGRect? {
        if let frameProvider { return frameProvider() }
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

private struct MGAnchorView: NSViewRepresentable {
    let anchor: MGScreenAnchor
    func makeNSView(context: Context) -> NSView {
        let v = MGPassthroughView()
        anchor.view = v
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { anchor.view = v }
}

/// An AppKit view that never takes a click.
package class MGPassthroughView: NSView {
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension View {
    /// Lets `anchor` report this view's frame on screen.
    package func mgAnchor(_ anchor: MGScreenAnchor) -> some View {
        background(MGAnchorView(anchor: anchor).allowsHitTesting(false))
    }
}

/// The screen a point (or the key window) is on, without its menu bar and Dock.
@MainActor
package func mgScreen(containing point: CGPoint) -> CGRect {
    let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSApp.keyWindow?.screen ?? NSScreen.main
    return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
}

/// Runs the floating surfaces: one menu chain, one popover and one tooltip at a time. It closes menus and popovers on
/// a click outside them, Esc, the app going to the background, or the window moving or resizing.
@MainActor
package final class MGFloating {
    package static let shared = MGFloating()

    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    /// The open menu chain (root first), or nil.
    package private(set) var menu: MGMenuSession?
    package private(set) var popover: (panel: MGFloatingPanel, onClose: () -> Void)?
    package let tooltip = MGTooltipController()

    package var isMenuOpen: Bool { menu != nil }
    /// Why the last menu or popover closed (for tests).
    package private(set) var lastCloseReason = ""
    /// The window the open menu or popover belongs to: only its moving, resizing or closing closes them (other
    /// windows come and go, such as the input-source indicator next to a text field's caret).
    private weak var hostWindow: NSWindow?
    package var isPopoverOpen: Bool { popover != nil }

    private init() {}

    // MARK: menus

    /// Opens a menu with its top-left corner at `point` (screen coordinates): a context menu.
    package func openMenu(_ items: [MGMenuItem], at point: CGPoint, in window: NSWindow?) {
        closeForMenu(from: window)
        let session = MGMenuSession(items: items, window: window)
        let size = session.root.size(maxHeight: SurfacePlacement.maxMenuHeight(screen: mgScreen(containing: point)))
        session.present(session.root, at: SurfacePlacement.atPoint(point, size: size, screen: mgScreen(containing: point)))
        begin(session)
    }

    /// Opens a menu under `anchor` (a pop-up button), at least as wide as it.
    package func openMenu(_ items: [MGMenuItem], below anchor: CGRect, in window: NSWindow?, searchable: Bool = false,
                  onClose: (() -> Void)? = nil) {
        closeForMenu(from: window)
        let session = MGMenuSession(items: items, window: window, searchable: searchable)
        session.onClose = onClose
        session.root.minWidth = anchor.width
        let screen = mgScreen(containing: CGPoint(x: anchor.midX, y: anchor.midY))
        let size = session.root.size(maxHeight: min(SurfacePlacement.maxMenuHeight(screen: screen), 520))
        session.present(session.root, at: SurfacePlacement.below(anchor, size: size, screen: screen))
        begin(session)
    }

    /// Closes what a new menu replaces: the open menu, and the popover unless the menu opens from inside it (a pop-up
    /// button in the popover), which then stays open under the menu. Closing it there hid its panel and forgot it, but
    /// the menu, a child of that panel, brought the panel back untracked: Esc no longer closed it.
    private func closeForMenu(from window: NSWindow?) {
        closeMenu()
        if let p = popover, let window, window === p.panel { return }
        closePopover()
    }

    /// The menu opens from the open popover (it stays open under the menu).
    private var menuIsInPopover: Bool {
        guard let p = popover, let w = menu?.window else { return false }
        return w === p.panel
    }

    private func begin(_ session: MGMenuSession) {
        menu = session
        // A menu in the popover belongs to the popover's window: that window's moves still close both.
        if popover == nil || session.window !== popover?.panel { hostWindow = session.window }
        tooltip.hide()
        installMonitors()
    }

    package func closeMenu() {
        guard let session = menu else { return }
        menu = nil
        session.closeAll()
        session.onClose?()
        removeMonitorsIfIdle()
    }

    // MARK: popovers

    /// Shows `content` 4 pt below `anchor` on popover glass.
    package func openPopover<Content: View>(_ content: Content, size: CGSize, below anchor: CGRect, in window: NSWindow?,
                                    onClose: @escaping () -> Void) {
        closeAll()
        let panel = MGFloatingPanel()
        let screen = mgScreen(containing: CGPoint(x: anchor.midX, y: anchor.midY))
        var frame = SurfacePlacement.below(anchor, size: size, screen: screen)
        frame.origin.x = min(max(anchor.midX - size.width / 2, screen.minX), screen.maxX - size.width)
        panel.show(MGPopoverSurface { content }, surface: frame, parent: window)
        popover = (panel, onClose)
        hostWindow = window
        installMonitors()
    }

    package func closePopover() {
        guard let p = popover else { return }
        popover = nil
        p.panel.hide()
        p.onClose()
        removeMonitorsIfIdle()
    }

    package func closeAll() {
        closeMenu()
        closePopover()
    }

    // MARK: events

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let m = NSEvent.addLocalMonitorForEvents(matching: mouse, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.mouseDown(e) ?? e }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.keyDown(e) ?? e }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.scroll(e) ?? e }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.closeAll() }
        }) { monitors.append(m) }
        let nc = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSWindow.willMoveNotification,
                     NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    // Our own panels move when they're shown; only the app's windows count.
                    if note.name != NSApplication.didResignActiveNotification {
                        guard let w = note.object as? NSWindow, let host = self?.hostWindow, w === host else { return }
                    }
                    self?.lastCloseReason = note.name.rawValue
                    self?.closeAll()
                }
            })
        }
    }

    private func removeMonitorsIfIdle() {
        guard menu == nil, popover == nil else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    /// Whether a screen point is on one of the open surfaces.
    private func onSurface(_ p: CGPoint) -> Bool {
        if let menu, menu.levels.contains(where: { $0.panel.surfaceFrame.contains(p) }) { return true }
        if let popover, popover.panel.surfaceFrame.contains(p) { return true }
        return false
    }

    private func screenPoint(_ e: NSEvent) -> CGPoint {
        e.window.map { $0.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
    }

    /// A click outside the open surfaces closes them and is used up, as with the system's menus.
    private func mouseDown(_ e: NSEvent) -> NSEvent? {
        let p = screenPoint(e)
        // A click on the popover around a menu opened from it closes just the menu (and is used up, like a click
        // outside a system menu).
        if menuIsInPopover, let menu, !menu.levels.contains(where: { $0.panel.surfaceFrame.contains(p) }),
           let popover, popover.panel.surfaceFrame.contains(p) {
            lastCloseReason = "click on the popover"
            closeMenu()
            return nil
        }
        if onSurface(p) { return e }
        lastCloseReason = "click outside (\(e.type.rawValue))"
        closeAll()
        return nil
    }

    private func keyDown(_ e: NSEvent) -> NSEvent? {
        if let menu {
            if e.modifierFlags.contains(.command) { closeMenu(); return e }
            menu.key(e)
            return nil
        }
        if popover != nil, e.keyCode == 53 { closePopover(); return nil }
        return e
    }

    private func scroll(_ e: NSEvent) -> NSEvent? {
        if onSurface(screenPoint(e)) { return e }
        if menu != nil { return nil }
        closePopover()
        return e
    }
}

/// The design system's Popover: popover glass, radius 10, a hairline and the popover shadow.
package struct MGPopoverSurface<Content: View>: View {
    @ViewBuilder package var content: Content
    package init(@ViewBuilder content: () -> Content) { self.content = content() }
    package var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .mgGlass(.popover, radius: MGRadius.lg)
            .mgHairline(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous))
    }
}

/// `.mgPopover`: the design system's popover, under the view it's attached to.
private struct MGPopoverModifier<Popover: View>: ViewModifier {
    @Binding var isPresented: Bool
    let size: CGSize
    @ViewBuilder var popover: () -> Popover
    @State private var anchor = MGScreenAnchor()

    func body(content: Content) -> some View {
        content
            .mgAnchor(anchor)
            .onChange(of: isPresented) { _, shown in
                if shown, let frame = anchor.screenFrame {
                    MGFloating.shared.openPopover(popover(), size: size, below: frame, in: anchor.window) {
                        isPresented = false
                    }
                } else if !shown, MGFloating.shared.isPopoverOpen {
                    MGFloating.shared.closePopover()
                }
            }
    }
}

extension View {
    package func mgPopover<Content: View>(isPresented: Binding<Bool>, size: CGSize,
                                  @ViewBuilder content: @escaping () -> Content) -> some View {
        modifier(MGPopoverModifier(isPresented: isPresented, size: size, popover: content))
    }
}

/// Named anchors on controls: where the Studio agent's pointer goes (`StudioFocusOverlay`) and what the chrome smoke
/// test clicks. A name is registered while its view is on screen; several views with one name: the latest to appear.
@MainActor
package enum MGTestAnchors {
    package static var anchors: [String: MGScreenAnchor] = [:]
    package static func frame(_ name: String) -> CGRect? {
        guard let a = anchors[name], let f = a.screenFrame, f.width > 0, f.height > 0 else { return nil }
        return f
    }
    /// The anchor's window (to tell the main window's controls from a sheet's or the panel's).
    package static func window(_ name: String) -> NSWindow? { anchors[name]?.window }
    /// Names registered now that start with `prefix`.
    package static func names(prefix: String) -> [String] { anchors.keys.filter { $0.hasPrefix(prefix) }.sorted() }
}

private struct MGTargetModifier: ViewModifier {
    let name: String
    @State private var anchor = MGScreenAnchor()

    func body(content: Content) -> some View {
        content.mgAnchor(anchor)
            .onAppear { MGTestAnchors.anchors[name] = anchor }
            .onChange(of: name) { old, new in
                if MGTestAnchors.anchors[old] === anchor { MGTestAnchors.anchors[old] = nil }
                MGTestAnchors.anchors[new] = anchor
            }
            .onDisappear { if MGTestAnchors.anchors[name] === anchor { MGTestAnchors.anchors[name] = nil } }
    }
}

extension View {
    /// Names this control for the Studio agent's pointer (and the smoke tests).
    package func mgTarget(_ name: String) -> some View { modifier(MGTargetModifier(name: name)) }
    /// `mgTarget` for a card in a scrolling page: also its scroll id, so the page can bring it into view.
    package func mgScrollTarget(_ name: String) -> some View { id(name).mgTarget(name) }
    /// The smoke tests' name for `mgTarget`.
    package func mgTestAnchor(_ name: String) -> some View { mgTarget(name) }
}
