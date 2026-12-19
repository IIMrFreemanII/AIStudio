import Foundation

/// The app's preferences. Every setting the app keeps goes through `AppDefaults.shared`, never `UserDefaults.standard`:
/// it is `.standard` for the user, and a suite of its own when the environment names one in
/// `METALGRAPHICS_DEFAULTS_SUITE`. MetalGraphics automation sets it for each session it launches (and removes the suite
/// when the session closes), and `Tools/test.py` sets it for each shard, so neither reads nor changes the user's
/// settings. Every `@AppStorage` names it as its store (`store: AppDefaults.shared`): `.defaultAppStorage` would miss
/// `Commands` and the views AppKit hosts.
public enum AppDefaults {
    /// The variable MetalGraphics' tools name a throwaway suite in (`UIStorage.defaults` in the library reads it too).
    public static let suiteEnvironmentKey = "METALGRAPHICS_DEFAULTS_SUITE"

    /// `UserDefaults` is thread-safe; the reference never changes after launch.
    public nonisolated(unsafe) static let shared: UserDefaults = resolve(ProcessInfo.processInfo.environment)

    /// Whether `shared` is a session's or a shard's own suite rather than the user's preferences.
    public static var isIsolated: Bool { shared !== UserDefaults.standard }

    /// The store an environment selects: the named suite, else `.standard`. An empty name, or one `UserDefaults`
    /// refuses (the app's own domain, `NSGlobalDomain`), falls back to `.standard`.
    public static func resolve(_ environment: [String: String]) -> UserDefaults {
        guard let name = environment[suiteEnvironmentKey], !name.isEmpty,
              name != Bundle.main.bundleIdentifier, let suite = UserDefaults(suiteName: name) else { return .standard }
        return suite
    }
}
