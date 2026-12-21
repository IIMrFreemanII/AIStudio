import Foundation
import MetalGraphicsAgent
import MetalGraphicsAgentUI
import MetalGraphicsAutomation
import NodesRemote

/// The agent link (docs/metalgraphics-migration-plan.md, 6.6): MetalGraphics' Agent app (`swift run Agent` in
/// `../MetalGraphics`) connects to a running AIStudio and drives it, through the app's automation commands
/// (`app_commands`, `app_command`) and the `ui_*` tools on its MetalGraphics windows. A developer tool: users never
/// see it. Its chats are the Agent app's, kept apart from AIStudio's own (`AIStudioAgentChats`). Its host has the app
/// graph (`AIStudioGraph`'s providers, then the link's chats and the windows), for the Agent app's `graph_*` tools.
@MainActor
package enum AIStudioAgentLink {
    package static let app = "AIStudio"
    package static let toolServer = "aistudio"
    /// The link's chat folder (under Application Support/MetalGraphics), not AIStudio's chats.
    package static let chatsFolder = "AIStudioAgentChats"
    package static let about = "AIStudio, a macOS studio of node-graph workflows that generate images, video, sound and "
        + "3D objects on Apple silicon (MLX), with chats, coding agents and studios for characters and movies. Its windows "
        + "are MetalGraphics trees; every user action is an automation command (docs/Automation.md lists them, with "
        + "their arguments; `aistudio.inspect` is the open tabs). graph_query finds what it holds by name: the open "
        + "workflows and their nodes, the results, the chats, characters, movies and 3D objects (mg://workflow/…, "
        + "mg://conversation/…). Never queue generations, load models or send a chat to a paid model unless asked. To "
        + "rebuild, use app_relaunch (it runs scripts/build-app.sh Debug): SwiftPM's `swift build`, which the build and "
        + "run_tests tools run, can't compile MLX's Metal shaders."

    /// The link being served, kept alive (nil: not serving).
    package private(set) static var served: AgentCommandApp?

    /// Whether this run serves the link: debug builds at launch, release builds only with
    /// `METALGRAPHICS_AGENT_LINK=1`; `METALGRAPHICS_AGENT_LINK=0` turns it off. Never under XCTest, and never in an
    /// automated run (a `--smoke-…`/`--perf-…` run, `--headless`, a session MetalGraphics' MCP launched) unless it
    /// asks for it with `METALGRAPHICS_AGENT_LINK=1`.
    package nonisolated static func shouldServe(environment: [String: String], automated: Bool, debug: Bool,
                                                testing: Bool) -> Bool {
        if testing { return false }
        switch environment["METALGRAPHICS_AGENT_LINK"] {
        case "0": return false
        case "1": return true
        default: return debug && !automated
        }
    }

    /// Serves the link when `shouldServe` says so: once, at did-finish-launching.
    package static func serveIfWanted(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard served == nil else { return }
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let automated = ServerConnection.isAutomatedRun || CommandLine.arguments.contains("--headless")
        let testing = NSClassFromString("XCTestCase") != nil || environment["XCTestConfigurationFilePath"] != nil
        guard shouldServe(environment: environment, automated: automated, debug: debug, testing: testing) else { return }
        AgentCommandApp.prepare(chatsFolder: chatsFolder)
        served = AgentCommandApp.serve(app: app, toolServer: toolServer, about: about,
                                       commands: { AIStudioAutomation.commands }, sourceRoot: AgentCommandApp.sourceRoot(),
                                       graph: AIStudioGraph.providers())
    }

    /// Whether the link's socket is up (the Agent app can find it).
    package static var isServing: Bool { served?.session.link.isServing ?? false }

    /// The link's host as the Agent app sees it, answered in process with no socket and no chats on disk (the
    /// smoke check's): a request of the link's protocol (`agent.host.describe`, `agent.host.call`…) and its answer.
    package static func request(_ request: AutomationValue) async throws -> AutomationValue {
        if inProcess == nil {
            let host = AgentCommandHost(appName: app, toolServer: toolServer, commands: { AIStudioAutomation.commands },
                                        about: about, projectRoot: AgentCommandApp.sourceRoot())
            let session = AgentSession(store: AgentChatStore(directory: nil), host: host, builtInRules: host.builtInRules)
            host.session = session
            host.installGraph(AIStudioGraph.providers(), session: session)
            inProcess = (host, session, InProcessAgentLink(session.link))
        }
        return try await inProcess!.link.sendAsync(request)
    }

    /// The in-process link's host, session (a session holds its host unowned) and transport.
    private static var inProcess: (host: AgentCommandHost, session: AgentSession, link: InProcessAgentLink)?
}
