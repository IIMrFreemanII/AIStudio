import AIStudioAppCore
import Agent
import AppKit
import LLMClient
import ChatKit

extension AppModel {
    /// The Studio agent itself (the app holds it only as its `StudioAgentPort`).
    package var studioAgent: StudioController { studio as! StudioController }
}

/// The agent as the app's port: what the app's windows, chats and pages ask of it.
extension StudioController: StudioAgentPort {
    package func isTalking(_ actor: StudioActor) -> Bool { cursor(actor).isTalking }

    package func open(chatID: UUID?) { app?.openStudioAgent(chatID) }

    package func toggle() { app?.toggleStudioAgent() }

    package func reply(_ doc: ChatDocument, key: LLMKey, client: LLMServerClient, add: @escaping (ChatTurn) -> Void) {
        app?.studioReply(doc, key: key, client: client, add: add)
    }

    package func step(_ callID: String) -> StudioStepFacts {
        StudioStepFacts(canRevert: reverts[callID] != nil && !reverted.contains(callID), reverted: reverted.contains(callID),
                        canRevisit: revisits[callID] != nil,
                        waitingOnUser: (chat?.permission?.call.id != callID) && waitingOnUser != nil)
    }

    package func perform(_ action: String) -> Bool {
        guard let app else { return false }
        return StudioPanelBridge.ensure(model: app).perform(action)
    }

    /// The agent for `app` (the app's factory, set in `main.swift`). Its `model` stays nil until its panel first
    /// opens, as before: the orb only wanders and watches the window once it's in use.
    package static func make(for app: AppModel) -> StudioController {
        let studio = StudioController()
        studio.app = app
        return studio
    }
}
