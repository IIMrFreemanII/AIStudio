import Agent
import AppKit
import LLMClient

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
    /// What a tool call's row in the agent's transcript offers (the chat surface draws it): Put Back, Show Where.
    func step(_ callID: String) -> StudioStepFacts
    /// An action of the panel's (`studio:<action>` from the chat surface: a step's Put Back or Show Where, the plan's
    /// and the gate's buttons, the header's). False when it can't be done now.
    func perform(_ action: String) -> Bool
}

/// A step row's extras in the Studio agent's chat.
package struct StudioStepFacts: Equatable, Sendable {
    /// Its free change can be put back (and hasn't been).
    package var canRevert = false
    /// It was put back.
    package var reverted = false
    /// A click goes back to where it happened.
    package var canRevisit = false
    /// A step waiting on the user (its cost sheet).
    package var waitingOnUser = false

    package init(canRevert: Bool = false, reverted: Bool = false, canRevisit: Bool = false, waitingOnUser: Bool = false) {
        self.canRevert = canRevert
        self.reverted = reverted
        self.canRevisit = canRevisit
        self.waitingOnUser = waitingOnUser
    }
}

/// No agent (a model made without the factory, e.g. in a test): nothing opens, nothing replies.
@MainActor
package final class NoStudioAgent: StudioAgentPort {
    package init() {}
    package var chat: ChatDocument? { nil }
    package var isWorking: Bool { false }
    package var pace: StudioPace { .watchable }
    package func isTalking(_ actor: StudioActor) -> Bool { false }
    package func talked(_ actor: StudioActor) {}
    package var mainWindow: NSWindow? { nil }
    package var scrollRequest: (target: String, id: UUID)? { nil }
    package func open(chatID: UUID?) {}
    package func toggle() {}
    package func reply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {}
    package func step(_ callID: String) -> StudioStepFacts { StudioStepFacts() }
    package func perform(_ action: String) -> Bool { false }
}
