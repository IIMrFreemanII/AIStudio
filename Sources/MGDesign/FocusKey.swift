import AppKit
import SwiftUI

/// F frames what's under the pointer: the node canvas frames the selection (or the whole graph), the 3D viewer frames
/// the model, an image viewer fits the image. One key monitor for the app; each area registers its view and an
/// action, and the smallest registered area under the pointer gets the key (a 3D viewer inside a node card wins over
/// the canvas around it). An action returns false to pass the key on (the canvas while a sheet covers it).
/// F while typing (a text field or editor has focus) or with ⌘/⌃/⌥/⇧ is left alone.
@MainActor
package final class FocusKey {
    package static let shared = FocusKey()

    private struct Target {
        weak var view: NSView?
        var action: () -> Bool
    }

    private var targets: [ObjectIdentifier: Target] = [:]
    private var monitor: Any?

    package func register(_ view: NSView, action: @escaping () -> Bool) {
        targets[ObjectIdentifier(view)] = Target(view: view, action: action)
        if monitor == nil {
            // Local monitors run on the main thread.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                nonisolated(unsafe) let e = event
                let taken = MainActor.assumeIsolated { FocusKey.shared.handle(e) }
                return taken ? nil : event
            }
        }
    }

    package func unregister(_ view: NSView) {
        targets[ObjectIdentifier(view)] = nil
        targets = targets.filter { $0.value.view != nil }
    }

    /// Plain F (no modifiers, not held down), not typed into a text field or editor.
    package static func isFocusKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "f",
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        return !(event.window?.firstResponder is NSText)
    }

    /// Runs the action of the smallest area under the pointer (`pointer` in window coordinates; nil asks the window).
    /// True when an action took the key.
    @discardableResult
    package func handle(_ event: NSEvent, pointer: NSPoint? = nil) -> Bool {
        guard Self.isFocusKey(event), let window = event.window else { return false }
        let at = pointer ?? window.mouseLocationOutsideOfEventStream
        let hits = targets.values.compactMap { t -> (CGFloat, () -> Bool)? in
            guard let v = t.view, v.window === window, !v.isHiddenOrHasHiddenAncestor else { return nil }
            let r = v.convert(v.bounds, to: nil)
            guard r.contains(at), r.width > 0, r.height > 0 else { return nil }
            return (r.width * r.height, t.action)
        }
        for (_, action) in hits.sorted(by: { $0.0 < $1.0 }) where action() { return true }
        return false
    }
}

/// A SwiftUI area that F acts on: `.background(FocusKeyArea { … })`. The action returns false to pass the key on.
package struct FocusKeyArea: NSViewRepresentable {
    package let action: () -> Bool
    package init(action: @escaping () -> Bool) { self.action = action }

    /// Never takes a click; only marks where the area is.
    package final class AreaView: NSView {
        package var action: () -> Bool = { false }
        package override func hitTest(_ point: NSPoint) -> NSView? { nil }
        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                FocusKey.shared.register(self) { [weak self] in self?.action() ?? false }
            } else {
                FocusKey.shared.unregister(self)
            }
        }
    }

    package func makeNSView(context: Context) -> AreaView {
        let v = AreaView()
        v.action = action
        return v
    }

    package func updateNSView(_ view: AreaView, context: Context) { view.action = action }
}
