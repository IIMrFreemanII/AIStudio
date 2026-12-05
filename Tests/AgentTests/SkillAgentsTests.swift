import Foundation
import Testing
@testable import Agent

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("skill-agents-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@discardableResult
private func writeSkill(_ base: URL, _ folder: String, _ text: String) throws -> URL {
    let d = base.appendingPathComponent(folder)
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    try text.write(to: d.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    return d
}

private func agents(_ field: String?) -> Set<AgentKind>? {
    let line = field.map { "agents: \($0)\n" } ?? ""
    return SkillStore.parse("---\ndescription: d\n\(line)---\nb", folder: URL(fileURLWithPath: "/x/s"), source: .personal)?.agents
}

struct SkillAgentsParseTests {
    @Test func agentsField() {
        #expect(agents(nil) == [.coding])
        #expect(agents("studio, object") == [.studio, .object])
        #expect(agents("[studio object]") == [.studio, .object])
        #expect(agents("[Studio, PROMPT]") == [.studio, .prompt])
        #expect(agents("all") == Set(AgentKind.allCases))
        #expect(agents("studio, bogus") == [.studio])
        #expect(agents("bogus") == [.coding])
        #expect(agents("") == [.coding])
    }
}

struct SkillAgentsLoadTests {
    @Test func loadFiltersByAgent() throws {
        let base = try tempDir()
        let personal = base.appendingPathComponent("p"), none = base.appendingPathComponent("none")
        try writeSkill(personal, "c", "---\ndescription: d\n---\nb")
        try writeSkill(personal, "s", "---\ndescription: d\nagents: studio\n---\nb")
        try writeSkill(personal, "so", "---\ndescription: d\nagents: studio, object\n---\nb")
        func names(_ a: AgentKind?) -> [String] {
            SkillStore.load(root: nil, personal: personal, claudeUser: none, bundled: none, agent: a).map(\.name)
        }
        #expect(names(nil) == ["c", "s", "so"])
        #expect(names(.coding) == ["c"])
        #expect(names(.studio) == ["s", "so"])
        #expect(names(.object) == ["so"])
        #expect(names(.prompt).isEmpty)
    }

    @Test func folderOrderLaterWins() throws {
        let base = try tempDir()
        let bundled = base.appendingPathComponent("b"), user = base.appendingPathComponent("u")
        let personal = base.appendingPathComponent("p"), root = base.appendingPathComponent("r")
        let all = "agents: all\n"
        for (dir, tag) in [(bundled, "bundled"), (user, "user"), (personal, "personal"), (root.appendingPathComponent(".claude/skills"), "project")] {
            try writeSkill(dir, "x", "---\ndescription: \(tag)\n\(all)---\n\(tag)")
        }
        try writeSkill(bundled, "only-bundled", "---\ndescription: ob\n---\nb")
        func load(_ root: URL?, _ dirs: (URL, URL, URL)) -> [Skill] {
            SkillStore.load(root: root, personal: dirs.2, claudeUser: dirs.1, bundled: dirs.0)
        }
        let order = SkillStore.folders(root: root, personal: personal, claudeUser: user, bundled: bundled)
        #expect(order.map(\.source) == [.bundled, .claudeUser, .personal, .claude, .project])
        let withProject = load(root, (bundled, user, personal))
        #expect(withProject.first { $0.name == "x" }?.description == "project")
        let noProject = load(nil, (bundled, user, personal))
        #expect(noProject.first { $0.name == "x" }?.source == .personal)
        let noPersonal = load(nil, (bundled, user, base.appendingPathComponent("missing")))
        #expect(noPersonal.first { $0.name == "x" }?.source == .claudeUser)
        let onlyBundled = load(nil, (bundled, base.appendingPathComponent("m1"), base.appendingPathComponent("m2")))
        #expect(onlyBundled.map(\.source) == [.bundled, .bundled] && onlyBundled.map(\.name) == ["only-bundled", "x"])
    }
}

struct BundledSkillsTests {
    @Test func installWritesOnceAndRewritesChanges() throws {
        let folder = try tempDir().appendingPathComponent("bundled")
        let file = folder.appendingPathComponent("a/SKILL.md")
        func modified() throws -> Date {
            try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        }
        let dirs = BundledSkills.install([(name: "a", text: "one")], into: folder)
        #expect(dirs == [folder.appendingPathComponent("a")])
        #expect(try String(contentsOf: file, encoding: .utf8) == "one")
        let first = try modified()
        Thread.sleep(forTimeInterval: 1.1)
        BundledSkills.install([(name: "a", text: "one")], into: folder)
        #expect(try modified() == first)
        BundledSkills.install([(name: "a", text: "two")], into: folder)
        #expect(try String(contentsOf: file, encoding: .utf8) == "two")
        #expect(try modified() > first)
        // Nothing is deleted.
        BundledSkills.install([(name: "b", text: "x")], into: folder)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
