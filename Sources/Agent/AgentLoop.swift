import Foundation
import LLMClient

/// Anything that streams chat completions (the GPU server's client, or a script in tests).
public protocol ChatStreaming: Sendable {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error>
}

extension OpenAIChatClient: ChatStreaming {}

/// How a tool call ended.
public enum ToolStatus: String, Codable, Sendable {
    case done, failed, denied
}

/// What the loop reports as it goes, in order.
public enum AgentEvent: Sendable {
    /// A model request starts (a new assistant message).
    case assistantStarted
    case delta(ChatEvent)
    /// The model's message is complete; its tool calls run next (if any).
    case assistantFinished(content: String, reasoning: String, toolCalls: [ToolCall])
    case toolStarted(call: ToolCall, preview: ToolPreview)
    case toolOutput(callID: String, chunk: String)
    case toolFinished(callID: String, output: ToolOutput, status: ToolStatus)
    /// The conversation so far was replaced by this summary (the context was filling up): later requests start from
    /// it.
    case compacted(summary: String)
    /// Auto mode's reviewer let a call run (`allowed`) or blocked it, and why.
    case reviewed(callID: String, allowed: Bool, reason: String)
    /// A message the user sent while the reply ran: the model reads it before its next step.
    case userMessage(String)
}

/// A call that needs the user's answer.
public struct PermissionRequest: Sendable {
    public var call: ToolCall
    public var preview: ToolPreview
    public var effect: ToolEffect
    public var inProject: Bool
    /// Why the command needs an answer every time (git safety), nil for an ordinary one.
    public var risk: String?
    /// Auto mode: why the reviewer handed this call to the user (it couldn't decide, or blocked too many).
    public var reviewNote: String?

    public init(call: ToolCall, preview: ToolPreview, effect: ToolEffect, inProject: Bool, risk: String? = nil,
                reviewNote: String? = nil) {
        self.risk = risk
        self.reviewNote = reviewNote
        self.call = call
        self.preview = preview
        self.effect = effect
        self.inProject = inProject
    }
}

public enum PermissionAnswer: Sendable, Equatable {
    case allow
    case deny
    /// Allow, and the same kind from now on in this chat (all edits, or this command's prefix).
    case allowAlways
    /// The user switched the permission mode while the card waited: decide the call again under the new mode.
    case recheck
}

public enum AgentOutcome: Sendable, Equatable {
    /// The model answered without asking for more tools.
    case finished
    /// It kept calling tools past the step limit.
    case stepLimit
}

public struct AgentConfig: Sendable {
    public var model: String
    public var tools: [any AgentTool]
    public var mode: PermissionMode
    public var rules: AllowRules
    public var maxSteps = 50
    public var reasoningEffort: String?
    /// Split `<think>` out of the content (servers without a reasoning parser).
    public var inlineThinking = false
    /// The model takes images: tools' images are sent to it (else it's told it can't see them).
    public var vision = false
    /// The model's context in tokens: when set, the loop compacts the conversation as it nears the limit.
    public var contextLimit: Int?
    /// The share of `contextLimit` that triggers compaction.
    public var compactAt = AgentConfig.defaultCompactAt
    /// The default `compactAt` (the context meter marks it).
    public static let defaultCompactAt = 0.75
    /// Auto mode's reviewer; without one, calls it would review ask the user.
    public var reviewer: AutoReviewer?
    /// Blocks in one reply after which the next reviewed call asks the user instead.
    public var maxBlocks = 3
    /// Sampling for every request (nil: the server's default).
    public var temperature: Double?
    public var topP: Double?
    /// The compaction summary's instructions (nil: `Compactor.summarySystem`, written for coding chats).
    public var summarySystem: String?
    /// Tools sent as stubs; the model loads their parameters with `tool_search`.
    public var deferredTools: Set<String> = []
    /// Which agent this is, in the tool-call log ("coding", "studio", "subagent", ...).
    public var logLabel = "agent"
    /// Where tool calls are logged (nil: not logged; tests pass their own or nil).
    public var callLog: ToolCallLog? = .shared

    public init(model: String, tools: [any AgentTool] = CodingTools.all, mode: PermissionMode = .ask,
                rules: AllowRules = AllowRules()) {
        self.model = model
        self.tools = tools
        self.mode = mode
        self.rules = rules
    }
}

/// The agent: ask the model, run the tools it calls (checking permissions, asking the user when the rules say so),
/// send back the results, repeat until it answers without tools. Cancelling the task stops it (a running command
/// is ended).
public enum AgentLoop {
    /// Tools whose consecutive calls in one message run at the same time: research subagents and Studio workers.
    public static let parallelTools: Set<String> = ["task", "delegate"]
    /// How many times in one run a Stop hook may send the agent back to work.
    static let maxStopContinuations = 3

    public static func run(client: any ChatStreaming, messages initial: [ChatMessage], config: AgentConfig,
                           context ctx: ToolContext,
                           ask: @escaping @Sendable (PermissionRequest) async -> PermissionAnswer,
                           rulesChanged: @escaping @Sendable (AllowRules) async -> Void = { _ in },
                           modeChanged: @escaping @Sendable (PermissionMode) async -> Void = { _ in },
                           events: @escaping @Sendable (AgentEvent) async -> Void) async throws -> AgentOutcome {
        var messages = initial
        var rules = config.rules
        let byName = Dictionary(config.tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let blocks = BlockCounter()
        ctx.mode = config.mode
        ctx.reasoningEffort = config.reasoningEffort
        _ = ctx.takeModeNote()
        ctx.vision = config.vision
        ctx.deferred = config.deferredTools
        var watch = StuckWatch()
        // Stop hooks that sent the agent back to work in this run (at most `maxStopContinuations`).
        var stopContinuations = 0
        for step in 0..<config.maxSteps {
            try Task.checkCancellation()
            // The user switched the mode mid-reply: the system prompt still describes the old one.
            if let m = ctx.takeModeNote() {
                messages.append(.user("(The user switched the permission mode just now. \(m.promptLine))"))
            }
            // Messages the user sent meanwhile: read before the next step, so they can steer the work.
            if step > 0, let inbox = ctx.userMessages {
                for text in await inbox() {
                    messages.append(.user(text))
                    await events(.userMessage(text))
                }
            }
            var request = ChatRequest(model: config.model, messages: messages)
            request.tools = config.tools.filter { $0.name != "exit_plan" || ctx.mode == .plan }
                .map { config.deferredTools.contains($0.name) ? ToolDeferral.stub($0.spec) : $0.spec }
            request.reasoningEffort = ctx.reasoningEffort
            request.temperature = config.temperature
            request.topP = config.topP
            await events(.assistantStarted)
            var acc = ReplyAccumulator(inlineThinking: config.inlineThinking)
            for try await e in client.stream(request) {
                acc.add(e)
                await events(.delta(e))
            }
            // Stopped: the stream may just end (not throw), which would read as a finished reply.
            try Task.checkCancellation()
            acc.finish()
            let calls = acc.tools.calls
            await events(.assistantFinished(content: acc.content, reasoning: acc.reasoning, toolCalls: calls))
            messages.append(ChatMessage(role: .assistant, parts: [.text(acc.content)], toolCalls: calls))
            if calls.isEmpty {
                guard let hooks = ctx.hooks else { return .finished }
                if hooks.state.takeStop() != nil { return .finished }
                guard stopContinuations < maxStopContinuations else { return .finished }
                let results = await hooks.run(.stop, input: ["stop_hook_active": stopContinuations > 0,
                                                             "permission_mode": ctx.mode.rawValue])
                let d = HookDecision.combine(results, event: .stop)
                if d.stopReason != nil { return .finished }
                guard let reason = d.block else { return .finished }
                stopContinuations += 1
                messages.append(.user("A Stop hook says: \(reason)"))
                continue
            }
            // What auto mode's reviewer sees: the user's words and the agent's calls, not tool results.
            let history = ReviewRequest.history(messages)
            let review = ReviewScope(reviewer: config.reviewer, users: history.users, calls: history.calls,
                                     blocks: blocks, maxBlocks: config.maxBlocks)

            let appendedFrom = messages.count
            var images: [String] = []
            var videos: [String] = []
            var results = [(output: ToolOutput, status: ToolStatus)?](repeating: nil, count: calls.count)
            // A call's result is shown as soon as it ends, not when the whole batch has (its row stopped spinning
            // only then: parallel subagents all looked busy until the slowest finished).
            let vision = config.vision
            let canReadSpills = byName["read_file"] != nil
            func settled(_ output: ToolOutput, _ call: ToolCall) -> ToolOutput {
                var o = output
                if !o.images.isEmpty, !vision { o.text += "\n(\(o.images.count) image(s) left out: this model can't see images.)" }
                // Only agents that can read the saved file get the cut version (the Studio-side agents have no
                // read_file: their results stay whole, as before).
                guard canReadSpills else {
                    if o.text.count > 120_000 { o.text = clip(o.text, max: 120_000) }  // web_fetch no longer cuts at 30k
                    return o
                }
                return ToolOutputSpill.apply(o, callID: call.id, folder: ctx.outputFolder)
            }
            let log = config.callLog
            let logLabel = config.logLabel
            let logModel = config.model
            func record(_ call: ToolCall, _ o: ToolOutput, _ st: ToolStatus, since t: Date) async {
                guard let log else { return }
                let text = o.text
                let failed = st != .done
                let keys = ((try? ToolArgs(json: call.arguments))?.raw.keys.sorted()) ?? []
                await log.append(ToolCallRecord(
                    agent: logLabel, model: logModel, tool: call.name, status: st,
                    ms: Int(Date().timeIntervalSince(t) * 1000), outputChars: text.count,
                    error: failed ? String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)) : nil,
                    argKeys: keys))
            }
            var i = 0
            while i < calls.count {
                try Task.checkCancellation()
                var j = i
                if AgentLoop.parallelTools.contains(calls[i].name) {
                    while j < calls.count, AgentLoop.parallelTools.contains(calls[j].name) { j += 1 }
                }
                if j - i >= 2 {
                    let group = Array(i..<j)
                    let modeBefore = ctx.mode
                    let rulesNow = rules
                    await withTaskGroup(of: (Int, ToolOutput, ToolStatus, Date).self) { g in
                        for k in group {
                            let call = calls[k]
                            g.addTask {
                                var own = rulesNow
                                let t = Date()
                                let (o, st) = await ToolCallScope.$id.withValue(call.id) {
                                    await runCall(call, byName: byName, rules: &own, ctx: ctx, review: review, ask: ask,
                                                  rulesChanged: rulesChanged, events: events)
                                }
                                return (k, o, st, t)
                            }
                        }
                        for await (k, o, st, t) in g {
                            let o = settled(o, calls[k])
                            await record(calls[k], o, st, since: t)
                            results[k] = (o, st)
                            await events(.toolFinished(callID: calls[k].id, output: o, status: st))
                        }
                    }
                    if ctx.mode != modeBefore { await modeChanged(ctx.mode) }
                    i = j
                } else {
                    let modeBefore = ctx.mode
                    let call = calls[i]
                    let t = Date()
                    let (o, st) = await ToolCallScope.$id.withValue(call.id) {
                        await runCall(call, byName: byName, rules: &rules, ctx: ctx, review: review, ask: ask,
                                      rulesChanged: rulesChanged, events: events)
                    }
                    let done = settled(o, call)
                    await record(call, done, st, since: t)
                    results[i] = (done, st)
                    await events(.toolFinished(callID: call.id, output: done, status: st))
                    if ctx.mode != modeBefore { await modeChanged(ctx.mode) }
                    i += 1
                }
            }
            for (k, call) in calls.enumerated() {
                guard let (output, _) = results[k] else { continue }
                if vision { images += output.images; videos += output.videos }
                messages.append(ChatMessage(role: .tool, parts: [.text(output.text)], toolCallID: call.id))
            }
            // Going round in circles (the same error again and again, a to-do step that doesn't move): say so once.
            let notes = watch.record(outputs: results.compactMap { $0?.output.text }, todos: ctx.todos,
                                     failures: calls.indices.compactMap { k in
                                         results[k].map { (calls[k].name, $0.status == .failed) }
                                     })
            // Tool messages are text only in the OpenAI API: images follow as a user message.
            if !images.isEmpty || !videos.isEmpty {
                let what = videos.isEmpty ? "images" : images.isEmpty ? "videos" : "images and videos"
                messages.append(ChatMessage(role: .user, parts: [.text("The \(what) from the tool results above, in order:")]
                                            + images.map { .image(url: $0) } + videos.map { .video(url: $0) }))
            }
            for note in notes { messages.append(.user(note)) }
            // A hook said the reply should end.
            if ctx.hooks?.state.takeStop() != nil { return .finished }

            if let limit = config.contextLimit {
                let used = (acc.promptTokens ?? Compactor.estimate(Array(messages[..<(appendedFrom - 1)])))
                    + (acc.completionTokens ?? 0) + Compactor.estimate(Array(messages[appendedFrom...]))
                let threshold = config.compactAt * Double(limit)
                if Double(used) > threshold {
                    let before = Compactor.estimate(messages)
                    messages = Compactor.trim(messages)
                    ctx.resetLoadedTools()  // the schemas left with the old messages
                    // The server's token count is the better measure; trimming only takes off what it saved.
                    let usedAfterTrim = used - max(0, before - Compactor.estimate(messages))
                    if Double(usedAfterTrim) > threshold {
                        do {
                            let summary = try await Compactor.summarize(client: client, model: config.model, messages: messages,
                                                                        limit: limit,
                                                                        system: config.summarySystem ?? Compactor.summarySystem)
                            var fresh: [ChatMessage] = []
                            if let first = messages.first, first.role == .system { fresh.append(first) }
                            fresh.append(.user(ChatTurn.summaryPrefix + summary + "\n\nContinue the task from where it left off."))
                            messages = fresh
                            ctx.instructions?.reset()  // the folder files the model had went with the old messages
                            await events(.compacted(summary: summary))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Carry on with the trimmed messages.
                        }
                    }
                }
            }
        }
        // Out of steps: one more request, without tools, so the user hears where things stand.
        try Task.checkCancellation()
        messages.append(.user(StuckWatch.stepLimitNote(config.maxSteps)))
        var request = ChatRequest(model: config.model, messages: messages)
        request.reasoningEffort = ctx.reasoningEffort
        request.temperature = config.temperature
        request.topP = config.topP
        await events(.assistantStarted)
        var acc = ReplyAccumulator(inlineThinking: config.inlineThinking)
        do {
            for try await e in client.stream(request) {
                if case .toolCall = e { continue }  // no tools now: a call it writes anyway is dropped
                acc.add(e)
                await events(.delta(e))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // No report: the step limit is still said.
        }
        try Task.checkCancellation()
        acc.finish()
        await events(.assistantFinished(content: acc.content, reasoning: acc.reasoning, toolCalls: []))
        return .stepLimit
    }

    static func runCall(_ call: ToolCall, byName: [String: any AgentTool], rules: inout AllowRules,
                        ctx: ToolContext, review: ReviewScope? = nil, ask: @Sendable (PermissionRequest) async -> PermissionAnswer,
                        rulesChanged: @Sendable (AllowRules) async -> Void,
                        events: @Sendable (AgentEvent) async -> Void) async -> (ToolOutput, ToolStatus) {
        guard let tool = byName[call.name] else {
            await events(.toolStarted(call: call, preview: ToolPreview(kind: .read, title: call.name)))
            return (ToolOutput("There is no tool named \(call.name). The tools are: \(byName.keys.sorted().joined(separator: ", ")).",
                               isError: true), .failed)
        }
        let args: ToolArgs
        do { args = try ToolArgs(json: call.arguments) } catch {
            await events(.toolStarted(call: call, preview: ToolPreview(kind: .read, title: call.name)))
            return (ToolOutput("\(error.localizedDescription)", isError: true), .failed)
        }
        if ctx.deferred.contains(call.name) {
            let missing = ToolDeferral.requiredKeys(tool.parameters).filter { args.raw[$0] == nil }
            ctx.markLoaded([call.name])
            if !missing.isEmpty {
                await events(.toolStarted(call: call, preview: ToolPreview(kind: .read, title: call.name)))
                return (ToolOutput("\(call.name) is a deferred tool; missing \(missing.joined(separator: ", ")): its parameters are now loaded:\n<functions>\n\(ToolDeferral.json(tool.spec))\n</functions>\nCall it again with them.",
                                   isError: true), .failed)
            }
        }
        let preview: ToolPreview
        do { preview = try tool.preview(args, ctx) } catch {
            await events(.toolStarted(call: call, preview: ToolPreview(kind: .read, title: call.name)))
            return (ToolOutput("\(call.name): \(error.localizedDescription)", isError: true), .failed)
        }
        await events(.toolStarted(call: call, preview: preview))
        let effect = preview.effect ?? tool.effect
        // Reads may also go to the skills' folders without asking.
        let inProject = preview.paths.allSatisfy(effect == .read ? ctx.canRead : ctx.inProject)
        // PreToolUse hooks: block the call, let it skip the permission decision, or make the user answer.
        var hookAllow = false
        var hookAsk = false
        if let hooks = ctx.hooks {
            let results = await hooks.run(.preToolUse, tool: call.name,
                                          input: ["tool_input": args.raw, "permission_mode": ctx.mode.rawValue])
            let d = HookDecision.combine(results, event: .preToolUse)
            if let why = d.stopReason { hooks.state.requestStop(why) }
            if let why = d.block {
                return (ToolOutput("A hook blocked this call: \(why)", isError: true), .denied)
            }
            hookAllow = d.permission == .allow
            hookAsk = d.permission == .ask
        }
        // Decided again when the user switches the mode while the call waits for their answer.
        decide: while true {
            var decision = PermissionEngine.decide(effect: effect, inProject: inProject, command: preview.command,
                                                   domain: preview.domain, app: preview.app, mode: ctx.mode, rules: rules)
            if hookAllow, !(ctx.mode == .plan && effect != .read && effect != .network) {
                decision = .allow
            } else if hookAsk {
                if case .deny = decision {} else { decision = .ask }
            }
            var reviewNote: String?
            if let why = preview.alwaysAsk, ctx.mode != .bypass, decision == .allow || decision == .review {
                decision = .ask
                reviewNote = why
            }
            if decision == .review {
                let risk = effect == .execute ? preview.command.flatMap(GitSafety.risk) : nil
                if review?.reviewer == nil {
                    decision = .ask
                    reviewNote = "Auto mode has no reviewer here, so you decide."
                } else if let review, await review.blocks.count >= review.maxBlocks {
                    decision = .ask
                    reviewNote = "The reviewer blocked \(review.maxBlocks) actions in this reply, so you decide this one."
                } else if let review, let reviewer = review.reviewer {
                    let verdict = await reviewer.review(ReviewRequest(
                        userMessages: review.users, recentCalls: review.calls, project: ctx.root.path, tool: call.name,
                        effect: effect, title: preview.title, command: preview.command, paths: preview.paths.map(\.path),
                        domain: preview.domain, app: preview.appName ?? preview.app, inProject: inProject, risk: risk))
                    if Task.isCancelled { return (ToolOutput("Stopped.", isError: true), .denied) }
                    switch verdict {
                    case .allow(let reason):
                        await events(.reviewed(callID: call.id, allowed: true, reason: reason))
                        decision = .allow
                    case .block(let reason):
                        await review.blocks.add()
                        await events(.reviewed(callID: call.id, allowed: false, reason: reason))
                        let why = reason.hasSuffix(".") ? reason : reason + "."
                        return (ToolOutput("Auto mode's reviewer blocked this: \(why) Don't retry it as is: take another way the user asked for, or ask the user.",
                                           isError: true), .denied)
                    case .unsure(let why):
                        decision = .ask
                        reviewNote = "The reviewer couldn't decide (\(why)), so you decide."
                    }
                }
            }
            switch decision {
            case .deny(let why):
                return (ToolOutput(why, isError: true), .denied)
            case .ask, .review:
                let risk = effect == .execute ? preview.command.flatMap(GitSafety.risk) : nil
                let answer = await ask(PermissionRequest(call: call, preview: preview, effect: effect, inProject: inProject,
                                                         risk: risk, reviewNote: reviewNote))
                if Task.isCancelled { return (ToolOutput("Stopped.", isError: true), .denied) }
                switch answer {
                case .deny:
                    return (ToolOutput("The user declined this \(call.name) call. Don't try it again; ask them what they'd like instead.",
                                       isError: true), .denied)
                case .allowAlways:
                    if effect == .edit, inProject { rules.edits = true }
                    if effect == .run { rules.runs = true }
                    if effect == .network, let d = preview.domain?.lowercased(), !d.isEmpty, !rules.domains.contains(d) {
                        rules.domains.append(d)
                    }
                    if effect == .observe, let a = preview.app, !rules.observeApps.contains(a) { rules.observeApps.append(a) }
                    if effect == .control, let a = preview.app, !rules.controlApps.contains(a) { rules.controlApps.append(a) }
                    if effect == .execute, risk == nil, preview.alwaysAsk == nil, let cmd = preview.command {
                        for prefix in AllowRules.prefixes(of: cmd) where !rules.commandPrefixes.contains(prefix) {
                            rules.commandPrefixes.append(prefix)
                        }
                    }
                    await rulesChanged(rules)
                case .allow:
                    break
                case .recheck:
                    continue decide
                }
            case .allow:
                break
            }
            break
        }
        ctx.callID = call.id
        var result: (ToolOutput, ToolStatus)
        do {
            let out = try await tool.run(args, ctx)
            result = (out, out.isError ? .failed : .done)
        } catch is CancellationError {
            return (ToolOutput("Stopped.", isError: true), .failed)
        } catch {
            result = (ToolOutput("\(call.name) failed: \(error.localizedDescription)", isError: true), .failed)
        }
        // PostToolUse hooks: their feedback and context follow the tool's output.
        if let hooks = ctx.hooks, !Task.isCancelled {
            let response: [String: Any] = ["output": result.0.text, "is_error": result.0.isError]
            let results = await hooks.run(.postToolUse, tool: call.name,
                                          input: ["tool_input": args.raw, "tool_response": response,
                                                  "permission_mode": ctx.mode.rawValue])
            let d = HookDecision.combine(results, event: .postToolUse)
            if let why = d.stopReason { hooks.state.requestStop(why) }
            if let why = d.block { result.0.text += "\n\nHook feedback: \(why)" }
            if let c = d.context { result.0.text += "\n\n\(c)" }
        }
        return result
    }
}

extension PermissionMode {
    /// What the system prompt says about this mode (and the note when the user switches to it mid-reply).
    public var promptLine: String {
        switch self {
        case .plan: return "You are in plan mode: only read and search (web_fetch is allowed). Don't edit files or run commands. When the plan is ready, call exit_plan with it: the user approves it, or asks for changes."
        case .ask: return "The user approves each edit and command, and may decline one: then ask what they want instead."
        case .acceptEdits: return "Edits in the project are applied without asking; the user approves each command."
        case .auto: return "Auto mode: your tool calls run without asking the user, but a reviewer checks risky ones (commands, the web, files outside the project) against what the user asked for. If one is blocked, don't retry it as is: take another way the user asked for, or ask the user."
        case .bypass: return "Edits and commands run without asking. Edits can be rewound from the chat; what commands do can't."
        }
    }
}

/// The system prompt for a coding chat: what the agent is, where it works, the project's instructions.
public enum ProjectContext {
    public static func systemPrompt(root: URL, mode: PermissionMode, date: Date = Date(),
                                     coAuthor: String? = nil, projectMap: String? = nil,
                                     flows: String? = nil, uiTools: Bool = false,
                                     userFiles: [URL] = InstructionFiles.userFiles()) async -> String {
        let git = await ShellRunner().run("git status --short --branch 2>/dev/null | head -40", cwd: root, timeout: 10)
        let isRepo = git.status == 0 && !git.output.isEmpty
        var gitInfo = "Not a git repository."
        var gitRules = ""
        if isRepo {
            gitInfo = "Git status:\n" + git.output.trimmingCharacters(in: .newlines)
            gitInfo += "\nDefault branch: \(await Git.defaultBranch(root))"
            let log = await Git.recentLog(root, count: 5)
            if !log.isEmpty { gitInfo += "\nRecent commits:\n" + log.joined(separator: "\n") }
            let trailer = coAuthor.map { "End each commit message with a blank line and this line: \($0). " } ?? ""
            gitRules = "Git: commit only when the user asks. Before committing, look at git status, git diff and git log, and write a message in the repository's style: a short summary line, then why. Don't commit secrets or unrelated files. If you're on the default branch and the user hasn't said otherwise, create a branch first. \(trailer)Never force-push, skip hooks (--no-verify), amend commits that were pushed, or change git config. Push or open a pull request only when asked; for a pull request use gh pr create with a short title and a body with a summary and a test plan.\n\n"
        }
        let files = InstructionFiles.load(root: root, user: userFiles)
        let section = InstructionFiles.promptSection(files)
        var instructions = section.isEmpty ? "" : "\n\n" + section
        if !files.isEmpty {
            instructions += "\n\nA folder's own AGENTS.md or CLAUDE.md comes with the first read_file of a file in it; follow it for work there."
        }
        var mapInfo = ""
        if let projectMap {
            mapInfo = "\n\nProject map: a code_graph tool answers \"where is X / what calls Y / what breaks if I change Z\" from a prebuilt graph of this project, with file:line. Call it first to find your way around, then read_file only the lines it points to (offset/limit). Don't grep or read whole files just to orient. Use code_graph instead of running graphify in run_command."
            if !projectMap.isEmpty { mapInfo += "\n" + projectMap }
        }
        var flowInfo = ""
        if let flows {
            flowInfo = "\n\nFlows: for a big job with independent parts, the flow tool runs a JavaScript script that starts many agents. API: agent(prompt, {label, phase, schema, mode: 'read'|'edit', effort}) → text, or the parsed object with schema, or {text, branch} for edit; parallel([() => agent(…), …]); pipeline(items, stage1, stage2); phase(title); log(msg); args; verifyEach(findings, {phase}) adds {verdict: {real, reason}} to each; implementAndCheck(task, {check: 'swift test'}) → {branch, passed, report}. Read agents only read; edit agents work in their own git worktree and branch. The script starts with export const meta = {name, description, phases: [{title}]} and ends with return <result>. Prompts must be complete: agents don't see this chat. effort sets an agent's thinking (e.g. 'low' for quick scouts, 'high' for verifiers and implementers; models with only on/off thinking take 'off'/'on'). Use plain tools for small jobs; the user approves each flow."
            if !flows.isEmpty { flowInfo += "\n" + flows }
        }
        var uiInfo = ""
        if uiTools {
            uiInfo = "\n\n" + """
            # Testing UI apps
            You can look at and use other Mac apps with the ui_* tools, one app at a time, named by `app`.
            - Start the app you built with run_command (background: true), e.g. `open path/to/App.app` or the built binary; wait a moment, then call ui_apps to find its name.
            - Read the window with ui_elements first and act by element id (ui_click element: "e12", ui_type with element). After each step, check the result (ui_elements again, or the screenshot that comes back) before the next one.
            - Use ui_screenshot when layout or looks matter; ui_click x/y are pixels of the last screenshot.
            - Record with ui_record (start, do the steps, stop) when the user wants to see a flow.
            - AIStudio itself, where you run, and other MetalGraphics apps are read and driven through their own automation, with no permission needed and with the app in the background: ui_apps says which. In AIStudio you can't act inside a chat (this one included) or choose Quit, Close or Hide.
            - The user approves each app once. Never type passwords, tokens or other secrets, and don't touch apps the task doesn't need. If a tool says a permission is missing, tell the user which one and stop.
            """
        }
        let modeLine = mode.promptLine
        let day = ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate])
        return """
        You are a coding agent working in the user's project on their Mac. Use the tools to read, search, edit \
        and run things; don't guess file contents. Read a file before editing it, and keep edits small and exact. \
        Run the project's build or tests after changes when you can, and report what you verified. When you're \
        done, say briefly what you changed. \(modeLine)

        Keep the user in the loop: before each group of tool calls, write one short sentence saying what you're \
        about to do and why (e.g. "Checking how SwiftPM builds Metal shaders."). Take the simplest way that works; \
        when an approach keeps failing (the same error two or three times), step back and pick a simpler one or \
        ask the user, rather than trying variation after variation. Start the real work in the project early: a \
        quick experiment elsewhere is fine, a long detour isn't. When the user writes while you work, answer them \
        first in a sentence, then carry on.

        Sessions: for an independent task that should run in parallel, start_session starts a separate session \
        (its own worktree by default) that reports back here; propose_session only suggests one. Pieces of your \
        current task stay here.

        Commands for the user: when one has to be run by them (plan mode, they declined it, it's interactive or \
        asks for a password, like gh auth login, sudo or ssh, or run_command can't do it), give it in a ```bash \
        block, one command per block where you can. The chat shows a Run button on it that runs it in their \
        terminal; afterwards read_terminal shows what happened.

        \(gitRules)Project folder: \(root.path)
        Today: \(day)
        Shell: zsh on macOS (no interactive commands; stdin is closed)
        \(gitInfo)\(uiInfo)\(instructions)\(mapInfo)\(flowInfo)
        """
    }
}

/// Keeping a long conversation inside the model's context: estimate its size, drop old tool output, summarize.
public enum Compactor {
    /// Rough tokens: characters of text and tool-call arguments / 4, plus 1,000 per image or video.
    public static func estimate(_ messages: [ChatMessage]) -> Int { TokenEstimate.of(messages) }

    static let removed = "[output removed to save context]"

    /// Old tool output (all but the last `keepLast` tool messages) over 200 characters is dropped.
    public static func trim(_ messages: [ChatMessage], keepLast: Int = 6) -> [ChatMessage] {
        let toolIndexes = messages.indices.filter { messages[$0].role == .tool }
        let old = Set(toolIndexes.dropLast(keepLast))
        var out = messages
        for i in old where out[i].text.count > 200 { out[i].parts = [.text(removed)] }
        return out
    }

    public static let summarySystem = "You compact a conversation between a user and a coding agent so the agent can continue with less context. Write a summary that keeps everything needed to continue: the user's requests and preferences, decisions made, files read and changed (paths and what changed), commands run and their results, errors, and the exact current state: what was being done and what comes next. Use short headed sections and bullets. Don't add anything new."

    public static func summarize(client: any ChatStreaming, model: String, messages: [ChatMessage],
                                 limit: Int?, system: String = summarySystem) async throws -> String {
        var parts: [String] = []
        for m in messages {
            switch m.role {
            case .system: continue
            case .user: parts.append("## User\n" + clip(m.text, max: 6_000))
            case .assistant:
                var s = "## Assistant\n" + clip(m.text, max: 6_000)
                for c in m.toolCalls { s += "\nCalls: \(c.name)(\(clip(c.arguments, max: 500)))" }
                parts.append(s)
            case .tool: parts.append("## Tool result\n" + clip(m.text, max: 2_000))
            }
        }
        let render = clip(parts.joined(separator: "\n\n"), max: max((limit ?? 32_768) * 2, 20_000))
        let request = ChatRequest(model: model, messages: [.system(system), .user(render + "\n\nWrite the summary now.")])
        var acc = ReplyAccumulator(inlineThinking: true)
        for try await e in client.stream(request) { acc.add(e) }
        acc.finish()
        let summary = acc.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty { throw ToolError("the summary came back empty") }
        return summary
    }
}
