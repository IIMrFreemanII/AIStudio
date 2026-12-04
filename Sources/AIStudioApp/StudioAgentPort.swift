import Agent
import AppKit
import LLMClient
import SwiftUI

/// The Studio agent as the app sees it. The agent is its own library *above* the app (StudioAgent: it drives every
/// part of the app and shows the chat views), so the app reaches it only through this port; `main.swift` hands the
/// app a factory for the real one (`AppModel.makeStudioAgent`).
@MainActor
package protocol StudioAgentPort: AnyObject {
    /// The agent's conversation (nil before its panel first opens), and whether it's replying.
    var chat: ChatDocument? { get }
    var isWorking: Bool { get }
    var pace: StudioPace { get }
    /// Whether an actor's orb is talking right now (its mouth moves), and that it just said something.
    func isTalking(_ actor: StudioActor) -> Bool
    func talked(_ actor: StudioActor)
    var mainWindow: NSWindow? { get }
    /// A request to scroll a card into view (`target` is its scroll id; `id` changes per request).
    var scrollRequest: (target: String, id: UUID)? { get }

    /// Opens its floating panel (on the conversation `chatID`, else the last one), or toggles it.
    func open(chatID: UUID?)
    func toggle()
    /// Answers the agent's conversation (the app's send path hands its chats with `isStudio` here).
    func reply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void)
    /// A tool call's row in the agent's transcript.
    func stepRow(doc: ChatDocument, call: ToolCall, result: ChatTurn?) -> AnyView
}

/// No agent (a model made without the factory, e.g. in a test): nothing opens, nothing replies.
@MainActor
final class NoStudioAgent: StudioAgentPort {
    var chat: ChatDocument? { nil }
    var isWorking: Bool { false }
    var pace: StudioPace { .watchable }
    func isTalking(_ actor: StudioActor) -> Bool { false }
    func talked(_ actor: StudioActor) {}
    var mainWindow: NSWindow? { nil }
    var scrollRequest: (target: String, id: UUID)? { nil }
    func open(chatID: UUID?) {}
    func toggle() {}
    func reply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {}
    func stepRow(doc: ChatDocument, call: ToolCall, result: ChatTurn?) -> AnyView { AnyView(EmptyView()) }
}
