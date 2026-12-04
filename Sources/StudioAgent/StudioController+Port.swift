import AIStudioAppCore
import Agent
import AppKit
import LLMClient
import SwiftUI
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

    package func stepRow(doc: ChatDocument, call: ToolCall, result: ChatTurn?) -> AnyView {
        AnyView(StudioStepRow(doc: doc, call: call, result: result))
    }

    /// The agent for `app` (the app's factory, set in `main.swift`). Its `model` stays nil until its panel first
    /// opens, as before: the orb only wanders and watches the window once it's in use.
    package static func make(for app: AppModel) -> StudioController {
        let studio = StudioController()
        studio.app = app
        return studio
    }
}
