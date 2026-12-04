import Agent
import Foundation
import LLMClient

/// A tool made of closures (the graph helper's tools all call into its session).
package struct HelperTool: AgentTool {
    package let name: String
    package let effect: ToolEffect
    package let description: String
    package let parameters: LLMClient.JSONValue
    let makePreview: @Sendable (ToolArgs) -> ToolPreview
    let body: @Sendable (ToolArgs, ToolContext) async throws -> ToolOutput

    package init(name: String, effect: ToolEffect, description: String, parameters: LLMClient.JSONValue,
         preview: @escaping @Sendable (ToolArgs) -> ToolPreview,
         run: @escaping @Sendable (ToolArgs) async throws -> ToolOutput) {
        self.init(name: name, effect: effect, description: description, parameters: parameters, preview: preview,
                  runIn: { args, _ in try await run(args) })
    }

    /// A tool that needs the run's context (whether the model sees, the video uploader).
    package init(name: String, effect: ToolEffect, description: String, parameters: LLMClient.JSONValue,
         preview: @escaping @Sendable (ToolArgs) -> ToolPreview,
         runIn: @escaping @Sendable (ToolArgs, ToolContext) async throws -> ToolOutput) {
        self.name = name
        self.effect = effect
        self.description = description
        self.parameters = parameters
        makePreview = preview
        body = runIn
    }

    package func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview { makePreview(args) }
    package func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput { try await body(args, ctx) }
}
