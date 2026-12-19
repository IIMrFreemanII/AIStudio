import Foundation
import Testing
@testable import AIStudioLibrary

@Suite struct AppDefaultsTests {
    @Test func noSuiteNamedIsTheUsersDefaults() {
        #expect(AppDefaults.resolve([:]) === UserDefaults.standard)
        #expect(AppDefaults.resolve([AppDefaults.suiteEnvironmentKey: ""]) === UserDefaults.standard)
    }

    @Test func aNamedSuiteKeepsItsWritesFromTheUsersDefaults() throws {
        let name = "aistudio-tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let suite = AppDefaults.resolve([AppDefaults.suiteEnvironmentKey: name])
        #expect(suite !== UserDefaults.standard)

        let key = "appDefaultsTests.\(UUID().uuidString)"
        suite.set("session", forKey: key)
        #expect(suite.string(forKey: key) == "session")
        #expect(UserDefaults.standard.string(forKey: key) == nil)
        #expect(UserDefaults(suiteName: name)?.string(forKey: key) == "session")
    }

    /// A setting written to `UserDefaults.standard` escapes a session's or a shard's suite: every one goes through
    /// `AppDefaults.shared`, every `AppStorage` names it as its store (`.defaultAppStorage` misses `Commands` and
    /// views AppKit hosts), and a deliberate exception says why with `// defaults: <reason>` on its line.
    @Test func sourcesReadSettingsThroughAppDefaults() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" && url.lastPathComponent != "AppDefaults.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("UserDefaults.standard") || text.contains("AppStorage(") else { continue }
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where !line.contains("// defaults:") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                && (line.contains("UserDefaults.standard") || (line.range(of: #"(?<!\w)AppStorage\("#, options: .regularExpression) != nil
                    && !line.contains("store: AppDefaults.shared"))) {
                found.append("\(url.path.replacingOccurrences(of: root.path + "/", with: "")):\(n + 1)")
            }
        }
        #expect(found.isEmpty, "use AppDefaults.shared (as an AppStorage's store too): \(found.joined(separator: ", "))")
    }
}
