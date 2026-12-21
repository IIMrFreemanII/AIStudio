import AIStudioLibrary
import AppKit
import MetalGraphicsLib

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Light, dark, or whatever macOS is set to: View ▸ Appearance and Settings ▸ General ▸ Appearance, kept in
/// `AppDefaults` under `appearance` ("system", "light", "dark", as before the shell moved off SwiftUI). Applied to
/// every window at once: AppKit's (`NSApp.appearance`, for the system's title bars, menus and panels) and the trees'
/// theme (`ThemeStore.shared.appearanceOverride`).
@MainActor
enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let defaultsKey = "appearance"

    var title: String { self.rawValue.capitalized }

    /// The setting now; anything else reads as `.system`.
    static var current: AppAppearance {
        AppDefaults.shared.string(forKey: defaultsKey).flatMap(AppAppearance.init(rawValue:)) ?? .system
    }

    private static var observer: (any NSObjectProtocol)?
    private static var applied: AppAppearance?

    /// Applies the setting now, and again whenever it changes. Once, at launch.
    static func follow() {
        apply()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: AppDefaults.shared, queue: .main
        ) { _ in MainActor.assumeIsolated { apply() } }
    }

    private static func apply() {
        let appearance = current
        guard appearance != applied else { return }
        applied = appearance
        switch appearance {
        case .system:
            NSApp.appearance = nil
            ThemeStore.shared.appearanceOverride = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
            ThemeStore.shared.appearanceOverride = .light
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
            ThemeStore.shared.appearanceOverride = .dark
        }
    }
}
