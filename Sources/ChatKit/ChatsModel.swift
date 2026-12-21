import AIStudioLibrary
import Agent
import Foundation
import GraphRuntime
import CharacterCore
import Characters
import MovieCore
import LLMClient
import NodesRemote
import Observation
import PromptStudio
import SwiftUI

/// Chats: the loaded and saved chats, the send loop and the agent runs, the chat models on the GPU servers, and the
/// chat UI (transcript, tool cards, composer, sessions list). The app owns one and is its host: the library folders and
/// connections, what is in front, and the features a chat reaches (coding workspace, characters, 3D objects, prompt
/// chats, the Studio agent, the graph helper). Each kind of chat but the plain one gets its reply from a handler the
/// app registers (`replyHandlers`).
@MainActor @Observable
package final class ChatsModel {
    /// Loaded chats: the recent ones (`isRecent`) and hidden sessions that are still working.
    package var chats: [ChatDocument] = []
    /// Saved chats, newest first (Chats panel).
    package var chatSummaries: [ChatSummary] = []
    /// A chat's attachment or media shown full-window (`ChatMediaViewer`).
    package var chatViewer: ChatViewerItem?
    /// The Add a Model from a Link sheet (language models on a GPU server), and an installed model's settings sheet.
    package var llmAddRequest: LLMAddRequest?
    package var llmSettingsRequest: LLMSettingsRequest?
    /// The harness answers prompt chats' cost cards itself (true: Run, false: Cancel); nil: the user does.
    package var promptChatAutoRun: Bool?
    /// A scripted model for prompt chats' replies (the fake-server smoke test).
    @ObservationIgnored package var promptChatClient: (any ChatStreaming)?
    /// A scripted model for 3D objects' agent chats (the fake-server smoke test).
    @ObservationIgnored package var object3DChatClient: (any ChatStreaming)?

    /// Set by the app right after it makes this model (the app owns it, so the reference is weak).
    @ObservationIgnored package weak var host: (any ChatsHost)!

    /// Connections to the MCP servers agents use (shared by all chats).
    @ObservationIgnored package let mcpHub = MCPHub()

    /// The reply of each kind of chat but the plain one (character, coding, Studio, 3D object, prompt, graph helper).
    @ObservationIgnored package var replyHandlers: [ChatKind: ReplyHandler] = [:]

    package init() { SessionNotifier.chats = self }

    /// The LLMs on the GPU servers, and keeping a chat's model warm.
    @ObservationIgnored package lazy var llm: LLMCatalog = {
        let c = LLMCatalog(connections: host.connections)
        c.focus = { [weak self] in
            // The chat in front, unless its reply has waited on its tools for long (see keepWarmToolCap).
            guard let self, let chat = self.activeChat, !self.inLongToolWait(chat) else { return nil }
            return chat.modelKey
        }
        c.working = { [weak self] in self?.workingModels ?? [] }
        return c
    }()

    /// The chat in front of the graph (nil: something else is in front); the app decides what is in front.
    package var activeChatID: UUID? {
        get { host.activeChatID }
        set { host.activeChatID = newValue }
    }
    package var activeChat: ChatDocument? { chats.first { $0.id == activeChatID } }

    /// Smoke tests, snapshots and preset export run against a throwaway library and never restore or save chats.
    package nonisolated static var isAutomatedRun: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--smoke") || $0.hasPrefix("--perf") || $0 == "--snapshot" || $0 == "--export-presets" }
            // A session MetalGraphics automation launched (its MCP `launch`) is isolated the same way.
            || ProcessInfo.processInfo.environment["METALGRAPHICS_AUTOMATION_MODE"] != nil
    }
}

/// The kinds of chat whose reply a feature gives.
package enum ChatKind: Hashable {
    case character, coding, studio, object3D, prompt, graphHelper

    /// Which kind a chat is (nil: a plain chat).
    @MainActor package init?(_ doc: ChatDocument) {
        if doc.isCharacter { self = .character }
        else if doc.projectURL != nil { self = .coding }
        else if doc.isStudio { self = .studio }
        else if doc.isObject3D { self = .object3D }
        else if doc.isPrompt { self = .prompt }
        else if doc.isGraphHelper { self = .graphHelper }
        else { return nil }
    }
}

/// A feature's reply to a chat: the chat, its model and server, how to add a turn (appended, or a branch next to the
/// turn being retried), and the turn being retried (nil for a new message).
package typealias ReplyHandler = @MainActor (_ doc: ChatDocument, _ key: LLMKey, _ client: LLMServerClient,
                                             _ add: @escaping (ChatTurn) -> Void, _ sibling: UUID?) -> Void

/// What chats need from the app.
@MainActor
package protocol ChatsHost: AnyObject {
    // MARK: The app: its folders, connections and alerts, and what is in front.
    var library: LibraryPaths { get }
    var connections: ConnectionStore { get }
    /// The chat in front (setting it brings that chat in front of a workflow, movie or 3D object).
    var activeChatID: UUID? { get set }
    var persistSettings: Bool { get }
    /// Where the chats' alerts and questions go (the main window draws them).
    var alerts: any AlertPresenting { get }
    /// A chat closed or was deleted: what was in front before it comes back.
    func chatLeftFront(_ id: UUID)
    /// Opens a chat that lives with a feature (the Studio agent's panel, a 3D object, a docked prompt chat, a tab's
    /// graph helper); false: it's an ordinary chat.
    func openChatElsewhere(_ id: UUID) -> Bool
    /// The graph helper docked next to the workflow in front (nil: none shown).
    var dockedHelper: ChatDocument? { get }
    var helperChats: [ChatDocument] { get set }
    var studio: any StudioAgentPort { get }
    var defaultChatModel: LLMKey? { get }
    var showServersPanel: Bool { get set }
    func openRecent(_ open: WelcomeRecents.Open)

    // MARK: The features chats reach: characters, prompt chats, 4K upscaling, 3D objects, the graph helper.
    /// A character chat's own items in the chat header (an empty view for other chats).
    func featureHeaderItems(_ doc: ChatDocument) -> AnyView
    /// A character chat's bar above the composer (an empty view for other chats).
    func featureComposerBar(_ doc: ChatDocument) -> AnyView
    /// The same as data, for the MetalGraphics chat: a character chat's header items, and its bar's rows.
    func featureHeaderEntries(_ doc: ChatDocument) -> [ChatHeaderEntry]
    func featureBarEntries(_ doc: ChatDocument) -> [ChatBarEntry]
    /// A chat came in front (character chats mark their messages seen).
    func chatShown(_ doc: ChatDocument)
    var charactersModel: CharactersModel { get }
    var showCharacterGallery: Bool { get set }
    func motionCharacter(_ doc: ChatDocument) -> CharactersModel.Companion?
    func requestMotion(_ doc: ChatDocument, clip: String, character c: CharactersModel.Companion)
    /// The prompt tools prompt chats use (and through them the Models library's LoRAs and fine-tunes).
    var promptsModel: PromptsModel { get }
    /// A docked prompt chat's node: whether a try can go into it now, and writing one into it.
    func canUseEngineTry(in doc: ChatDocument) -> Bool
    func useEngineTry(_ t: EngineTry, in target: PromptBuilderTarget)
    func canUpscale(_ url: URL) -> Bool
    var upscaling: [URL: String] { get set }
    func upscale(_ url: URL, fast: Bool, source: WelcomeRecents.Open?)
    /// Starts a 3D object from a picture, or opens a GLB as one.
    func makeObject3D(fromPicture url: URL, title: String?)
    func openModelAsObject3D(_ url: URL, title: String?)
    /// The graph and name of a helper chat's workflow tab (nil: the tab is closed).
    func helperWorkflowInfo(_ chat: ChatDocument) -> (graph: Graph, name: String)?
    func undoHelperEdit(_ chat: ChatDocument)
}

