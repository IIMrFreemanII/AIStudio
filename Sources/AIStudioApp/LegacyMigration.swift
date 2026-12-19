import AIStudioLibrary
import Foundation
import MLXDiffusionCore
import Security

/// Carries an install from before the rename (MLXComfyUI) over to AIStudio: the folders, then the settings. Runs
/// before anything reads either. Keychain tokens move lazily, when they're first read (see `LegacyKeychain`).
enum LegacyMigration {
    static let doneKey = "migratedFromMLXComfyUI"

    static func run() {
        LegacyNames.migrateFolders()
        migrateDefaults()
    }

    /// Copies the settings the old app saved (keys this app hasn't set yet), with paths under the old folders
    /// pointed at the new ones.
    static func migrateDefaults() {
        let defaults = AppDefaults.shared
        guard !defaults.bool(forKey: doneKey) else { return }
        let own = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let current = defaults.persistentDomain(forName: own) ?? [:]
        for domain in LegacyNames.defaultsDomains where domain != own {
            for (key, value) in defaults.persistentDomain(forName: domain) ?? [:] where current[key] == nil {
                defaults.set(upgraded(value), forKey: key)
            }
        }
        defaults.set(true, forKey: doneKey)
    }

    private static func upgraded(_ value: Any) -> Any {
        switch value {
        case let s as String: return LegacyNames.upgradedPath(s)
        case let a as [String]: return a.map(LegacyNames.upgradedPath)
        case let d as Data:
            // JSON-encoded settings (the added model folders) hold paths too, with `/` escaped as `\/`.
            guard var text = String(data: d, encoding: .utf8) else { return d }
            for (old, new) in LegacyNames.folderMoves {
                text = text.replacingOccurrences(of: old.path + "/", with: new.path + "/")
                    .replacingOccurrences(of: old.path.replacingOccurrences(of: "/", with: "\\/") + "\\/",
                                          with: new.path.replacingOccurrences(of: "/", with: "\\/") + "\\/")
            }
            return Data(text.utf8)
        default: return value
        }
    }
}
