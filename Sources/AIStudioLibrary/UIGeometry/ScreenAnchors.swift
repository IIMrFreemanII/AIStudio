import AppKit

/// Named places on screen: where the Studio agent's pointer goes (`StudioOverlay`; its tools aim at
/// names) and what the smoke checks look for. Every surface that moves feeds its names from its tree's frames
/// (`EditorAnchors.set` in the app). A name holds its latest frame and window, asked each time they are read; one set
/// again replaces the last.
@MainActor
public enum ScreenAnchors {
    private struct Anchor {
        let frame: () -> CGRect?
        let window: () -> NSWindow?
        /// Who set it, when it says so: `remove(_:owner:)` then removes only its own.
        weak var owner: AnyObject?
    }

    private static var anchors: [String: Anchor] = [:]

    /// Names `frame` (in screen coordinates) in `window`, both read when asked.
    public static func set(_ name: String, owner: AnyObject? = nil, frame: @escaping () -> CGRect?,
                           window: @escaping () -> NSWindow?) {
        anchors[name] = Anchor(frame: frame, window: window, owner: owner)
    }

    /// Forgets `name`; with an `owner`, only while that owner still holds it.
    public static func remove(_ name: String, owner: AnyObject? = nil) {
        if let owner, anchors[name]?.owner !== owner { return }
        anchors[name] = nil
    }

    /// The name's frame on screen, nil while it has none or an empty one.
    public static func frame(_ name: String) -> CGRect? {
        guard let a = anchors[name], let f = a.frame(), f.width > 0, f.height > 0 else { return nil }
        return f
    }

    /// The name's window (to tell the main window's controls from a sheet's or the panel's).
    public static func window(_ name: String) -> NSWindow? { anchors[name]?.window() }

    /// Whether `name` is registered now, with a frame or not.
    public static func contains(_ name: String) -> Bool { anchors[name] != nil }

    /// The names registered now that start with `prefix`, sorted.
    public static func names(prefix: String = "") -> [String] {
        anchors.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }
}
