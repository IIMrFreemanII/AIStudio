import AIStudioAppCore
import AIStudioGraph
import Foundation
import MetalGraphicsAutomation

extension SmokeTest {
    /// The app graph (`AIStudioGraph`, docs/metalgraphics-migration-plan.md 6.8) on this run's model: the `appgraph.*`
    /// commands find the open workflow and its nodes, see a rename, and read a new chat, movie and 3D object; and the
    /// agent link's host answers `graph_query` with it, as the Agent app asks.
    @MainActor
    static func checkAppGraph(_ model: AppModel, check: (Bool, String) -> Void,
                              run: (String, AutomationValue) async -> AutomationValue?) async {
        let tab = model.active
        let workflow = AIStudioGraphContent.workflowID(tab.id)
        let savedName = tab.name
        defer { tab.name = savedName }
        tab.name = "Graph Smoke Workflow"

        let inspected = await run("appgraph.inspect", [:])
        let kinds = inspected?["kinds"] ?? .null
        check((kinds["workflow"].number ?? 0) == Double(model.tabs.count) && (kinds["node"].number ?? 0) > 0
                && (kinds["window"].number ?? 0) > 0,
              "appgraph.inspect: the workflows, their nodes and the windows (\(inspected?["nodes"].number ?? 0) nodes)")

        let found = await run("appgraph.query", ["query": "Graph Smoke Workflow", "kinds": ["workflow"]])
        check(found?["text"].string?.contains(workflow) == true, "appgraph.query finds the renamed workflow by its name")
        let explained = await run("appgraph.explain", ["id": .string(workflow)])
        let nodeIDs = tab.graph.nodes.map { AIStudioGraphContent.nodeID(tab.id, $0.id) }
        check(!nodeIDs.isEmpty && nodeIDs.allSatisfy { explained?["text"].string?.contains($0) == true },
              "appgraph.explain lists the workflow's \(nodeIDs.count) nodes")
        if let first = tab.graph.nodes.first {
            let path = await run("appgraph.path", ["from": "mg://workflows", "to": .string(AIStudioGraphContent.nodeID(tab.id, first.id))])
            check(path?["text"].string?.contains(workflow) == true, "appgraph.path goes from the workflows through the tab to its node")
            let byType = await run("appgraph.query", ["query": .string(first.type), "kinds": ["node"]])
            check(byType?["text"].string?.contains(AIStudioGraphContent.nodeID(tab.id, first.id)) == true,
                  "appgraph.query finds a node by its type (\(first.type))")
        }
        // One document of each kind the studios open (a new chat, movie and 3D object, in this run's library).
        _ = await run("chat.new", ["kind": "chat"])
        _ = await run("movie.new", [:])
        _ = await run("object3d.new", [:])
        check(!model.chats.isEmpty && !model.movies.isEmpty && !model.objects.isEmpty, "a chat, a movie and a 3D object are open")
        let report = await run("appgraph.report", [:])
        let text = report?["text"].string ?? ""
        check(text.contains("workflows: \(model.tabs.count) open"), "appgraph.report counts the open workflows")
        check(text.contains("chats: \(model.chats.count) loaded"), "appgraph.report counts the chats")
        check(text.contains("studios: \(model.characters.count) characters, \(model.movies.count) movies open, \(model.objects.count) 3D objects open"),
              "appgraph.report counts the studios' documents")
        if let chat = model.chats.first {
            let e = await run("appgraph.explain", ["id": .string(AIStudioGraphContent.chatID(chat.id))])
            check(e?["text"].string?.contains("conversation") == true, "appgraph.explain reads a chat")
        }
        if let movie = model.movies.first {
            let e = await run("appgraph.explain", ["id": .string(AIStudioGraphContent.movieID(movie.id))])
            check(e?["text"].string?.contains("movie") == true, "appgraph.explain reads a movie")
        }
        if let object = model.objects.first {
            let e = await run("appgraph.explain", ["id": .string(AIStudioGraphContent.objectID(object.id))])
            check(e?["text"].string?.contains("object3d") == true, "appgraph.explain reads a 3D object")
        }

        // Over the agent link, as the Agent app's graph_* tools ask.
        do {
            let described = try await AIStudioAgentLink.request(["op": "agent.host.describe"])
            check(described["systemPrompt"].string?.contains("no app graph") == false, "agent link: the host has an app graph")
            let answer = try await AIStudioAgentLink.request(["op": "agent.host.graphTool", "tool": "graph_query",
                                                               "arguments": ["query": "Graph Smoke Workflow"],
                                                               "chatID": .string(UUID().uuidString)])
            let answered = answer["text"].string ?? answer["content"].array?.compactMap { $0["text"].string }.joined() ?? "\(answer)"
            check(answer["isError"].bool != true && answered.contains(workflow), "agent link graph_query finds the workflow")
            let summary = try await AIStudioAgentLink.request(["op": "agent.host.graphSummary", "label": "your last turn"])
            check(summary.string?.contains("workflows:") == true, "agent link: the per-turn graph block has the workflows' line")
        } catch {
            check(false, "agent link graph request threw \(error)")
        }
    }
}
