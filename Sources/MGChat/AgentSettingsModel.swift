import Foundation
import MetalGraphicsLib
import ReactiveUI

/// One row of a list in Settings ▸ Coding Agent: an MCP server, a hook, a recent hook run, a skill, a scheduled prompt,
/// or a tool's line in Tool Use. Plain values the bridge writes; `id` is what the row's controls ask about.
public struct AgentSettingsRow: Equatable, Sendable {
    public var id: String = ""
    public var title: String = ""
    /// A second line or a caption beside the title.
    public var detail: String = ""
    /// A role for `detail`: "success", "warning", "destructive" or "" (secondary).
    public var tone: String = ""
    /// A switch's value, where the row has one.
    public var on: Bool = true
    /// The row's controls are off (an untrusted project's server, a schedule whose chat is gone).
    public var disabled: Bool = false
    public init(id: String = "", title: String = "", detail: String = "", tone: String = "", on: Bool = true,
                disabled: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        self.tone = tone
        self.on = on
        self.disabled = disabled
    }
}

/// A line of Tool Use's table: a tool's calls, failures, denials and most common error.
public struct ToolUseRow: Equatable, Sendable {
    public var tool: String = ""
    public var calls: Int = 0
    public var failed: Int = 0
    public var percent: String = ""
    public var denied: Int = 0
    public var topError: String = ""
    /// Its errors, most common first, shown when it is selected.
    public var errors: [String] = []
    public init() {}
}

/// What Settings ▸ Coding Agent shows and edits (docs/metalgraphics-migration-plan.md, phase 5.11): the coding
/// agent's settings on the library's `Form`. The app's bridge mirrors `AppDefaults` and `ChatsModel` into it and
/// applies the tree's edits back; buttons that run, open or trust something ask main through the store.
@Model
public final class AgentSettingsModel {
    public static let shared = AgentSettingsModel()

    // Web search: whether a key is saved, and what is typed (Save sends it; the app clears it).
    public var searchKeySaved: Bool = false
    public var searchKeyDraft: String = ""

    public var autoModeRules: String = ""
    public var branchPrefix: String = "aistudio/"
    public var gitCoAuthor: Bool = true
    public var sandboxCommands: Bool = true

    // The project map: on or off, graphify's path ("" when not installed), whether uv can install it.
    public var codeGraph: Bool = true
    public var graphifyPath: String = ""
    public var canInstallGraphify: Bool = false
    public var installingGraphify: Bool = false
    public var installError: String = ""

    // Flows: agents at a time (0 for Auto) and per flow.
    public var flowConcurrency: Int = 0
    public var flowMaxAgents: Int = 30

    public var notifySessions: Bool = true
    public var memoryOn: Bool = true
    public var toolCallCount: Int = 0

    // MCP: on or off, the app's servers, the front coding chat's project ("" when none), its servers and trust.
    public var mcpEnabled: Bool = true
    public var mcpServers: [AgentSettingsRow] = []
    public var mcpProject: String = ""
    public var mcpProjectServers: [AgentSettingsRow] = []
    public var mcpProjectTrusted: Bool = true
    /// The config files' errors, one line each.
    public var mcpErrors: [String] = []

    public var schedules: [AgentSettingsRow] = []

    // Hooks: on or off, the app's, the project's (as for MCP), the files' errors, the recent runs.
    public var hooksEnabled: Bool = true
    public var hooks: [AgentSettingsRow] = []
    public var hooksProject: String = ""
    public var projectHooks: [AgentSettingsRow] = []
    public var hooksProjectTrusted: Bool = true
    public var hookErrors: [String] = []
    public var hookRuns: [AgentSettingsRow] = []

    public var skills: [AgentSettingsRow] = []

    // Tool Use: the sheet, its filters (by name, "" for all) and their choices, the table, the row selected.
    public var toolUseShown: Bool = false
    public var toolUseAgent: String = ""
    public var toolUseModel: String = ""
    public var toolUseAgents: [String] = []
    public var toolUseModels: [String] = []
    public var toolUseRows: [ToolUseRow] = []
    public var toolUseSelected: String = ""
    public var toolUseConfirmClear: Bool = false

    public init() {}
}

/// What the Coding Agent tab asks the app to do on main: what its buttons do that is not a value.
public enum AgentSettingsAction: Equatable, Sendable {
    case saveSearchKey, removeSearchKey, installGraphify
    case studioMemory, toolUse, toolUseClose, toolUseReveal, toolUseClear, toolUseClearConfirm, toolUseClearCancel
    case toolUseSelect(String), toolUseAgent(String), toolUseModel(String)
    case openMCPFile, trustMCPProject, reconnectMCP(String), setMCPServer(String, Bool)
    case openHooksFile, trustHooksProject
    case setSkill(String, Bool), showSkillsFolder, newSkill
    case setSchedule(String, Bool), deleteSchedule(String)
}

/// The Coding Agent tab's store: its model, the Studio memory sheet's (MGChat's memory sheet, on a store of its own),
/// and the way back to main.
public final class AgentSettingsStore: @unchecked Sendable {
    public static let shared = AgentSettingsStore()

    public let model: AgentSettingsModel
    /// The Studio memory sheet: MGChat's `ChatMemorySheet` on these (its actions are `.invoke("studio", …)`).
    public let memory: ChatSheetsModel
    public let memoryActions: ChatSurfaceStore
    private let lock = NSLock()
    private var perform: @MainActor @Sendable (AgentSettingsAction) -> Void = { _ in }

    public init(model: AgentSettingsModel = .shared, memory: ChatSheetsModel = ChatSheetsModel(),
                memoryActions: ChatSurfaceStore = ChatSurfaceStore()) {
        self.model = model
        self.memory = memory
        self.memoryActions = memoryActions
    }

    public func setActions(perform: @escaping @MainActor @Sendable (AgentSettingsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    /// From a tree, on its window thread: runs on main.
    public func request(_ action: AgentSettingsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
