import Foundation
import LLMClient
import Testing
@testable import Agent

struct CodingSkillsTests {
    @Test func textsParse() throws {
        #expect(CodingSkills.all.map(\.name) == ["init", "review", "security-review"])
        for (name, text) in CodingSkills.all {
            let skill = try #require(SkillStore.parse(text, folder: URL(fileURLWithPath: "/x/\(name)"), source: .bundled))
            #expect(skill.name == name)
            #expect(!skill.description.isEmpty)
            #expect(skill.agents == [.coding])
            #expect(!skill.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test func installAndLoad() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("coding-skills-\(UUID().uuidString)")
        let none = base.appendingPathComponent("none")
        BundledSkills.install(CodingSkills.all, into: base)
        func names(_ a: AgentKind) -> [String] {
            SkillStore.load(root: nil, personal: none, claudeUser: none, bundled: base, agent: a).map(\.name)
        }
        #expect(names(.coding) == ["init", "review", "security-review"])
        #expect(names(.studio).isEmpty)
    }

    @Test func noticeIsNotSentToModel() throws {
        var t = ChatTranscript()
        t.append(ChatTurn(role: .user, text: "hi"))
        var n = ChatTurn(role: .assistant, text: "")
        n.notice = "Model: X"
        t.append(n)
        t.append(ChatTurn(role: .assistant, text: "hello"))
        let m = t.messages(system: false)
        #expect(m.count == 2)
        #expect(m.map(\.role) == [.user, .assistant])
    }

    @Test func turnWithoutNoticeDecodes() throws {
        var turn = ChatTurn(role: .assistant, text: "a")
        turn.notice = "n"
        let data = try JSONEncoder().encode(turn)
        var obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj.removeValue(forKey: "notice")
        let back = try JSONDecoder().decode(ChatTurn.self, from: JSONSerialization.data(withJSONObject: obj))
        #expect(back.notice == nil)
        #expect(back.text == "a")
    }
}
