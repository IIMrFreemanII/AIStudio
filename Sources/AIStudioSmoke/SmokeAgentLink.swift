import AIStudioAppCore
import Foundation
import MetalGraphicsAutomation

extension SmokeTest {
    /// The agent link (`AIStudioAgentLink`, docs/metalgraphics-migration-plan.md 6.6): this smoke run serves none (an
    /// automated run), when it serves and when not, and the link's host answered in process as the Agent app sees it:
    /// its description names AIStudio and its tools, `app_commands` lists the app's commands, and `app_command` runs
    /// `aistudio.inspect`.
    @MainActor
    static func checkAgentLink(check: (Bool, String) -> Void) async {
        check(!AIStudioAgentLink.isServing, "agent link: a smoke run serves none")
        let serve = AIStudioAgentLink.shouldServe
        check(serve([:], false, true, false), "agent link: a debug build serves it at launch")
        check(!serve([:], false, false, false), "agent link: a release build doesn't")
        check(serve(["METALGRAPHICS_AGENT_LINK": "1"], false, false, false), "agent link: a release build does with METALGRAPHICS_AGENT_LINK=1")
        check(!serve(["METALGRAPHICS_AGENT_LINK": "0"], false, true, false), "agent link: METALGRAPHICS_AGENT_LINK=0 turns it off")
        check(!serve([:], true, true, false), "agent link: an automated run doesn't")
        check(serve(["METALGRAPHICS_AGENT_LINK": "1"], true, true, false), "agent link: an automated run does when it asks")
        check(!serve(["METALGRAPHICS_AGENT_LINK": "1"], false, true, true), "agent link: never under XCTest")

        do {
            let described = try await AIStudioAgentLink.request(["op": "agent.host.describe"])
            check(described["appName"].string == "AIStudio", "agent link describe: appName \(described["appName"].string ?? "none")")
            check(described["profile"]["toolServer"].string == "aistudio", "agent link describe: tool server aistudio")
            let tools = Set((described["catalog"].array ?? []).compactMap { $0["name"].string })
            check(["app_commands", "app_command", "ui_inspect", "ui_act", "ui_capture", "perf"].allSatisfy(tools.contains),
                  "agent link describe: the command and ui_* tools (\(tools.count) tools)")
            check(described["systemPrompt"].string?.contains("docs/Automation.md") == true, "agent link describe: the prompt points at docs/Automation.md")
            let turn: AutomationValue = ["turnID": .string(UUID().uuidString), "chatID": .string(UUID().uuidString)]
            let listed = try await AIStudioAgentLink.request(["op": "agent.host.call", "tool": "app_commands", "arguments": [:], "turn": turn])
            let names = Set(Self.outcomeText(listed).split(separator: "\n").map(String.init))
            let expected = Set(AIStudioAutomation.commands.keys)
            check(!expected.isEmpty && names == expected, "agent link app_commands: all \(expected.count) commands (\(names.count) listed)")
            let inspected = try await AIStudioAgentLink.request(["op": "agent.host.call", "tool": "app_command",
                                                                 "arguments": ["name": "aistudio.inspect"], "turn": turn])
            check(inspected["isError"].bool != true && Self.outcomeText(inspected).contains("\"tabs\""),
                  "agent link app_command aistudio.inspect: \(Self.outcomeText(inspected).prefix(80))")
        } catch {
            check(false, "agent link request threw \(error)")
        }
    }

    /// An outcome's text, as the link sends it.
    private static func outcomeText(_ outcome: AutomationValue) -> String {
        outcome["text"].string ?? outcome["content"].array?.compactMap { $0["text"].string }.joined() ?? "\(outcome)"
    }
}
