import Agent
import AppKit
import LLMClient
import MGDesign
import SwiftUI

/// One tool call as a step, as in Claude Code: a line (status, what it does, how long it runs) with its result under it
/// (a short line, a diff, a command's last lines, its pictures); a click opens the full details. While it waits, the
/// permission question.
package struct ToolCard: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    let call: ToolCall
    /// The tool turn with its result (nil until the call starts).
    let result: ChatTurn?
    @State private var hovering = false
    /// A memory change was taken back with the card's Undo.
    @State private var undone = false

    package init(doc: ChatDocument, call: ToolCall, result: ChatTurn?) {
        self.doc = doc; self.call = call; self.result = result
    }

    /// Opened or closed by hand (kept in the chat, so a rebuilt row remembers); nil: the default.
    var open: Bool? { doc.toolOpen[call.id] }
    var status: String { doc.toolStatus(result) }
    var asking: Bool { doc.permission?.call.id == call.id }
    var isCommand: Bool { call.name == "run_command" }
    var isDiff: Bool { call.name == "edit_file" || call.name == "multi_edit" || call.name == "write_file" }
    /// A subagent: while it works, the card lists its steps.
    var isTask: Bool { call.name == "task" }
    /// A string argument of the call.
    func arg(_ key: String) -> String? {
        (try? ToolArgs(json: call.arguments))?.string(key).flatMap { $0.isEmpty ? nil : $0 }
    }
    /// A graph helper change: its list of changes is shown.
    var isGraphEdit: Bool { call.name == "edit_graph" || call.name == "set_prompt" }
    /// The file a call read or wrote, to show it in the Files tab (coding chats, files inside the project).
    var fileTarget: (path: String, line: Int?)? {
        guard doc.isCoding, ["read_file", "edit_file", "multi_edit", "write_file"].contains(call.name),
              let args = try? ToolArgs(json: call.arguments), let path = args.string("path"),
              model.relativeProjectPath(doc, path) != nil else { return nil }
        return (path, call.name == "read_file" ? args.int("offset") : nil)
    }

    /// `open_page`'s address as the agent gave it.
    var pageArg: String? { (try? ToolArgs(json: call.arguments))?.string("url") }
    /// The page an `open_page` call showed (what it loaded, else its address; a project path as a file).
    var pageURL: URL? {
        if let d = result?.toolDetail, let u = URL(string: d), u.scheme != nil { return u }
        // The same rules as the tool: an address with a scheme, localhost:port, else a file in the project.
        guard let s = pageArg?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.contains("://") { return URL(string: s) }
        if s.lowercased().hasPrefix("localhost:") || s.hasPrefix("127.0.0.1:") { return URL(string: "http://" + s) }
        return doc.projectURL.map { s.hasPrefix("/") ? URL(fileURLWithPath: s) : $0.appendingPathComponent(s) }
    }

    /// Tools that only look (read, list, search, fetch): back to back, they group into one line (`StepLayout`).
    static let lookTools: Set<String> = ["read_file", "list_files", "search", "web_fetch", "web_search", "open_page",
                                         "use_skill", "code_graph", "command_output", "list_sessions", "read_terminal",
                                         "ui_apps", "ui_elements", "ui_screenshot"]

    package var body: some View {
        // Opened by hand, else by ⌃O (every step opened); asking, what it would do (the diff, the command); a graph
        // change shows its list of changes.
        let expanded = open ?? (doc.transcript.showAllSteps == true || asking || (isGraphEdit && status == "done"))
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { doc.toolOpen[call.id] = !expanded }
                } label: {
                    HStack(spacing: 8) {
                        statusIcon.frame(width: 14)
                        // Not started yet (queued behind a question): what it will do, not the tool's name.
                        Text(result?.toolTitle ?? StepSummary.activity(name: call.name, arguments: call.arguments))
                            .font(.mgCallout).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(status == "denied" ? MG.secondaryLabel : MG.label)
                            .layoutPriority(1)
                        if isDiff, let d = result?.toolDetail {
                            let (a, r) = counts(d)
                            if a > 0 { Text("+\(a)").font(.mgFootnote).foregroundStyle(MG.success) }
                            if r > 0 { Text("−\(r)").font(.mgFootnote).foregroundStyle(MG.destructive) }
                        }
                        if status == "running", !asking { runningClock }
                        if let review = doc.reviews[call.id] {
                            Image(systemName: review.allowed ? "checkmark.shield" : "xmark.shield")
                                .font(.system(size: 10))
                                .foregroundStyle(review.allowed ? MG.tertiaryLabel : MG.warning)
                                .mgHelp((review.allowed ? "Auto mode's reviewer allowed this" : "Auto mode's reviewer blocked this")
                                        + (review.reason.isEmpty ? "." : ": " + review.reason))
                                .accessibilityLabel(review.allowed ? "Reviewed and allowed" : "Blocked by the reviewer")
                        }
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                            .foregroundStyle(MG.tertiaryLabel).rotationEffect(.degrees(expanded ? 90 : 0))
                            .opacity(hovering || expanded ? 1 : 0.001)
                        Spacer(minLength: 4)
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .mgHelp(expanded ? "Hide the details" : "Show the details")
                if call.name == "open_page", doc.isCoding, let url = pageURL {
                    Button { model.openWebPage(doc, url) } label: {
                        Image(systemName: "globe")
                    }
                    .buttonStyle(.mg(.icon))
                    .controlSize(.small)
                    .mgHelp("Show the page in the side panel")
                    .accessibilityLabel("Show Page")
                }
                if ["memory_write", "memory_delete"].contains(call.name), status == "done", let store = model.memoryStore(for: doc),
                   let name = arg("name") {
                    Button(undone ? "Undone" : "Undo") {
                        if (try? store.undo(MemoryStore.sanitize(name))) == true { undone = true }
                    }
                    .buttonStyle(.mg(.bordered))
                    .controlSize(.small)
                    .disabled(undone)
                    .mgHelp("Take this memory change back")
                }
                if let target = fileTarget {
                    Button { model.showProjectFile(doc, path: target.path, line: target.line) } label: {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.mg(.icon))
                    .controlSize(.small)
                    .mgHelp("Show the file in the side panel")
                    .accessibilityLabel("Show File")
                }
            }
            Group {
                if call.name == "flow", status != "running", let id = doc.flowRunID(for: call, result: result),
                   let run = model.flowController(id) {
                    FlowRunCard(run: run)
                } else if expanded {
                    details
                } else {
                    preview
                }
            }
            .padding(.leading, 22)
            if asking, let request = doc.permission {
                PermissionCard(doc: doc, request: request).padding(.top, 4)
            }
        }
        .padding(.horizontal, asking ? 10 : 2)
        .padding(.vertical, asking ? 8 : 1)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(asking ? MG.controlBackground : .clear))
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous), color: asking ? MG.accent : .clear)
        .onHover { hovering = $0 }
        .mgTestAnchor("tool-step:\(call.id)")
    }

    /// Under a closed step, as in Claude Code: an edit's diff, a command's last lines (live while it runs), a
    /// subagent's newest steps, the pictures, videos and 3D models it made, else its short result line.
    @ViewBuilder
    var preview: some View {
        if isTask {
            subagentPreview
        } else if isCommand, !asking {
            commandTail
        } else if isDiff, status == "done", let d = result?.toolDetail, !d.isEmpty {
            DiffView(diff: d, maxHeight: 300).padding(.top, 2)
        } else if hasMedia {
            toolMedia.padding(.top, 2)
        } else if let line = resultLine {
            StepResultLine(text: line, tint: status == "failed" ? MG.destructive : MG.secondaryLabel)
        }
    }

    /// The short line under a finished step ("120 lines", "12 passed", the error).
    var resultLine: String? {
        guard let result, status != "running" else { return nil }
        return StepSummary.result(name: call.name, arguments: call.arguments, status: status, text: result.text,
                                  detail: result.toolDetail)
    }

    /// A command's last four lines of output (live while it runs) and how many came before; a click opens it all.
    @ViewBuilder
    var commandTail: some View {
        let text = status == "running" ? (doc.toolOutputs[call.id] ?? "") : (result?.text ?? "")
        let tail = StepSummary.tail(Self.commandOutput(text, running: status == "running"), lines: 4)
        VStack(alignment: .leading, spacing: 1) {
            if let line = resultLine { StepResultLine(text: line, tint: status == "failed" ? MG.destructive : MG.secondaryLabel) }
            if !tail.lines.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tail.lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.mgMono).foregroundStyle(MG.secondaryLabel).lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .mgTestAnchor("command-tail:\(call.id)")
            }
            if tail.hidden > 0 {
                Button("+\(tail.hidden) \(tail.hidden == 1 ? "line" : "lines")") {
                    withAnimation(.easeOut(duration: 0.15)) { doc.toolOpen[call.id] = true }
                }
                .buttonStyle(.mg(.borderless)).font(.mgFootnote)
            }
        }
    }

    /// A finished command's result starts "exit status N" (the model's copy); the output is what's after it.
    static func commandOutput(_ text: String, running: Bool) -> String {
        guard !running, text.hasPrefix("exit status "), let nl = text.firstIndex(of: "\n") else { return text }
        return String(text[text.index(after: nl)...])
    }

    /// A subagent: its newest three steps and "+N more" while it works; "Done · 14 steps" after.
    @ViewBuilder
    var subagentPreview: some View {
        let source = status == "running" ? (doc.toolOutputs[call.id] ?? "") : (result?.toolDetail ?? "")
        let steps = source.split(separator: "\n").filter { $0.hasPrefix("•") }
            .map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }
        VStack(alignment: .leading, spacing: 1) {
            if status == "running" {
                if steps.count > 3 {
                    Text("+\(steps.count - 3) more \(steps.count - 3 == 1 ? "step" : "steps")")
                        .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
                }
                ForEach(Array(steps.suffix(3).enumerated()), id: \.offset) { _, s in
                    StepResultLine(text: s)
                }
                if steps.isEmpty { StepResultLine(text: "Thinking…") }
            } else if let line = resultLine {
                StepResultLine(text: line, tint: status == "failed" ? MG.destructive : MG.secondaryLabel)
            }
        }
        .mgTestAnchor("task-steps:\(call.id)")
    }

    /// On a running step's line: how long it has run.
    var runningClock: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(StepClock.clock(ctx.date.timeIntervalSince(result?.date ?? ctx.date)))
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).monospacedDigit()
                .mgTestAnchor("running:\(call.id)")
        }
    }

    @ViewBuilder
    var statusIcon: some View {
        if asking {
            Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundStyle(MG.warning)
                .mgHelp("Waiting for your answer")
        } else {
            StepDot(status: status)
        }
    }

    @ViewBuilder
    var details: some View {
        if isDiff, let d = result?.toolDetail, !d.isEmpty {
            DiffView(diff: d)
        } else if isCommand {
            VStack(alignment: .leading, spacing: 6) {
                Text("$ " + (result?.toolDetail ?? "")).font(.mgMono).textSelection(.enabled)
                let live = doc.toolOutputs[call.id]
                let text = status == "running" ? (live ?? "") : (result?.text ?? "")
                if !text.isEmpty {
                    ScrollView {
                        Text(String(text.suffix(20_000))).font(.mgMono).foregroundStyle(MG.secondaryLabel)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    .mgScrollIndicators()
                }
            }
        } else if isGraphEdit, status == "done", let t = result?.text {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(t.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    let l = String(line)
                    let note = l.hasPrefix("Not runnable") || l.hasPrefix("The workflow is valid") || l.hasPrefix("ids:")
                    Label(l, systemImage: note ? (l.hasPrefix("Not") ? "exclamationmark.triangle" : "checkmark") : "circle.fill")
                        .labelStyle(GraphChangeLabelStyle(note: note, warn: l.hasPrefix("Not")))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if isTask {
            VStack(alignment: .leading, spacing: 6) {
                if let p = arg("prompt") {
                    Text(String(p.prefix(600))).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Done: the steps it took (one "• title" a line), then its report.
                let steps = status == "running" ? "" : (result?.toolDetail ?? "").split(separator: "\n")
                    .filter { $0.hasPrefix("•") }.joined(separator: "\n")
                let text = status == "running" ? (doc.toolOutputs[call.id] ?? "") : (steps.isEmpty ? "" : steps + "\n\n") + (result?.text ?? "")
                if !text.isEmpty {
                    ScrollView {
                        Text(String(text.suffix(20_000))).font(.mgMono).foregroundStyle(MG.secondaryLabel)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    .mgScrollIndicators()
                } else if status == "running" {
                    Text("Thinking…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
            }
            .mgTestAnchor("task-steps:\(call.id)")
        } else if call.name == "flow", status == "running" {
            // Asking to run (or running): what will run.
            if let script = arg("script") {
                ScrollView {
                    Text(script).font(.mgMono).foregroundStyle(MG.secondaryLabel).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
                .mgScrollIndicators()
                .mgTestAnchor("flow-script:\(call.id)")
            } else if let name = arg("name") {
                Text("The saved flow “\(name)”").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
        } else if call.name == "todo_write", let d = result?.toolDetail {
            Text(d).font(.mgFootnote).textSelection(.enabled)
        } else {
            Text(String((result?.text ?? call.arguments).prefix(4000)))
                .font(.mgMono).foregroundStyle(MG.secondaryLabel).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if hasMedia { toolMedia.padding(.top, 6) }
        if status == "failed" || status == "denied", let t = result?.text, !isCommand {
            Text(t).font(.mgFootnote).foregroundStyle(status == "denied" ? MG.secondaryLabel : MG.destructive)
                .padding(.top, 4)
        }
    }

    var hasMedia: Bool { !(result?.images.isEmpty ?? true) || !(result?.toolFiles?.isEmpty ?? true) }

    /// A `ui_*` call's screenshots (thumbnails that open the viewer) and recordings (played here).
    @ViewBuilder
    var toolMedia: some View {
        let folder = model.chatStore.filesFolder(doc.id)
        let images = result?.images ?? []
        let isDraft = call.name == "draft"
        // A draft's result starts "Try N:"; its pictures are the try (a clip's: 4 of its frames, when the model got those
        // instead of the clip itself).
        let label = isDraft ? (result?.text.split(separator: ":").first.map(String.init).flatMap { $0.hasPrefix("Try ") ? $0 : nil } ?? "Draft")
            : "Screenshot"
        VStack(alignment: .leading, spacing: 8) {
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(images.enumerated()), id: \.element) { i, name in
                            if let image = NSImage(contentsOf: folder.appendingPathComponent(name)) {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                    .frame(height: isDraft && images.count == 1 ? 260 : 120)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        model.chatViewer = ChatViewerItem(
                                            urls: images.map { folder.appendingPathComponent($0) }, index: i,
                                            titles: images.indices.map { label + (images.count > 1 ? " \(isDraft ? "frame " : "")\($0 + 1)" : "") })
                                    }
                                    .mgHelp("\(label) (click to view)")
                                    .mgTestAnchor("tool-image:\(name)")
                            }
                        }
                    }
                }
            }
            let files = result?.toolFiles ?? []
            let models = Self.modelFiles(files)
            let modelURLs = models.map { folder.appendingPathComponent($0) }
            let modelTitles = models.map { Self.model3DTitle($0) }
            ForEach(models, id: \.self) { name in
                ChatModel3DCard(url: folder.appendingPathComponent(name), title: Self.model3DTitle(name),
                                siblings: modelURLs, siblingTitles: modelTitles, height: 240)
                    .mgTestAnchor("tool-model3d:\(name)")
            }
            let clips = files.filter { !["glb", "usdz"].contains(($0 as NSString).pathExtension.lowercased()) }
            ForEach(clips, id: \.self) { name in
                let kind = name.localizedCaseInsensitiveContains("turntable") ? "Turntable" : "Recording"
                ChatVideoCard(url: folder.appendingPathComponent(name), title: isDraft ? label : kind,
                              siblings: clips.map { folder.appendingPathComponent($0) },
                              siblingTitles: clips.indices.map { (isDraft ? label : kind) + (clips.count > 1 ? " \($0 + 1)" : "") },
                              height: isDraft ? 260 : 240)
                    .mgTestAnchor("tool-video:\(name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The model files among a result's files: every glb, and the usdz that have no glb of the same name beside them.
    package static func modelFiles(_ names: [String]) -> [String] {
        let glbs = Set(names.filter { ($0 as NSString).pathExtension.lowercased() == "glb" }
            .map { ($0 as NSString).deletingPathExtension })
        return names.filter {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ext == "glb" || (ext == "usdz" && !glbs.contains(($0 as NSString).deletingPathExtension))
        }
    }

    /// A card's name for a model file: "3f2a91c0-v3.glb" → "3D model · v3"; anything else → "3D model".
    package static func model3DTitle(_ name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let parts = base.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].count == 8, parts[0].allSatisfy(\.isHexDigit),
           parts[1].hasPrefix("v"), let n = Int(parts[1].dropFirst()) {
            return "3D model · v\(n)"
        }
        return "3D model"
    }

    func counts(_ diff: String) -> (Int, Int) { Self.diffCounts(diff) }

    /// Lines added and removed in a unified diff.
    static func diffCounts(_ diff: String) -> (Int, Int) {
        var a = 0, r = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { a += 1 }
            if line.hasPrefix("-"), !line.hasPrefix("---") { r += 1 }
        }
        return (a, r)
    }
}

/// A unified diff: line numbers, a +/− column, added lines green and removed ones red, ⋯ between hunks.
/// At most `rowLimit` lines are drawn, with a note giving the total: a huge diff (a big untracked file in the Changes
/// pane) laid out as one stack of 200 000 rows crashed the app.
package struct DiffView: View {
    let diff: String
    var maxHeight: CGFloat? = 320

    package init(diff: String, maxHeight: CGFloat? = 320) { self.diff = diff; self.maxHeight = maxHeight }

    static let rowLimit = 5000

    package var body: some View {
        let all = DiffNumbers.rows(diff)
        let rows = all.count > Self.rowLimit ? Array(all.prefix(Self.rowLimit)) : all
        let digits = String(rows.compactMap(\.number).max() ?? 0).count
        let numbered = rows.contains { $0.number != nil }
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    if row.gap {
                        Text("⋯").font(.mgMono).foregroundStyle(MG.tertiaryLabel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, numbered ? CGFloat(digits) * 8 + 14 : 6)
                    } else {
                        let tint = row.sign == "+" ? MG.success : row.sign == "-" ? MG.destructive : MG.secondaryLabel
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            if numbered {
                                Text(row.number.map(String.init) ?? "")
                                    .foregroundStyle(MG.tertiaryLabel)
                                    .frame(width: CGFloat(digits) * 8, alignment: .trailing)
                                    .padding(.trailing, 6)
                            }
                            Text(row.sign.map(String.init) ?? " ").foregroundStyle(tint).frame(width: 12, alignment: .leading)
                            Text(row.text.isEmpty ? " " : row.text).foregroundStyle(tint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.mgMono)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(row.sign == "+" ? MG.success.opacity(0.10) : row.sign == "-" ? MG.destructive.opacity(0.10) : .clear)
                    }
                }
                if all.count > rows.count {
                    Text("Showing the first \(rows.count.formatted()) of \(all.count.formatted()) lines. Open the file to see the rest.")
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        .padding(.horizontal, 6).padding(.vertical, 8)
                        .mgTestAnchor("diff-truncated")
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxHeight: maxHeight ?? .infinity)
        .mgScrollIndicators()
    }
}

/// "Allow this edit?" with Allow, Always allow, Deny.
package struct PermissionCard: View {
    let doc: ChatDocument
    let request: PermissionRequest

    package init(doc: ChatDocument, request: PermissionRequest) { self.doc = doc; self.request = request }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question).font(.mgCallout.weight(.medium))
            if !request.inProject {
                Label("This is outside the project folder.", systemImage: "exclamationmark.triangle")
                    .font(.mgFootnote).foregroundStyle(MG.warning)
            }
            if let risk = request.risk {
                Label(risk, systemImage: "exclamationmark.triangle")
                    .font(.mgFootnote).foregroundStyle(MG.warning)
            }
            if let note = request.reviewNote {
                Label(note, systemImage: "checkmark.shield")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            HStack(spacing: 8) {
                Button("Allow") { doc.answer(.allow) }
                    .buttonStyle(.mg(.prominent))
                    .keyboardShortcut(.defaultAction)
                if let always = alwaysTitle {
                    Button(always) { doc.answer(.allowAlways) }.buttonStyle(.mg(.bordered))
                }
                // No Esc shortcut: Esc pressed for something else denied by accident.
                Button("Deny") { doc.answer(.deny) }
                    .buttonStyle(.mg(.bordered))
                Spacer()
            }
        }
    }

    var question: String {
        switch request.effect {
        case .read: return "Allow reading outside the project?"
        case .edit: return "Allow this change to \(request.preview.paths.first.map(\.lastPathComponent) ?? "the file")?"
        case .execute: return "Run this command?"
        case .graphEdit: return "Change the workflow?"
        case .run:
            let title = (try? ToolArgs(json: request.call.arguments))?.string("title")
            switch request.call.name {
            case "start_session": return "Start a new session\(title.map { " “\($0)”" } ?? "")?"
            case "hand_off": return "Hand this task off to a new session?"
            default: return "Run the workflow?"
            }
        case .network: return "Read \(request.preview.domain ?? "this web page")?"
        case .orchestrate: return "Run this flow?"
        case .observe: return "Let the agent look at \(request.preview.appName ?? "this app")?"
        case .control: return "Let the agent use the mouse and keyboard in \(request.preview.appName ?? "this app")?"
        case .studio: return "\(request.preview.title)?"
        case .destructive: return "\(request.preview.title)? This can't be undone in the app."
        }
    }

    var alwaysTitle: String? {
        if request.risk != nil { return nil }
        switch request.effect {
        case .edit where request.inProject: return "Allow All Edits in This Chat"
        case .execute:
            guard let cmd = request.preview.command else { return nil }
            let ps = AllowRules.prefixes(of: cmd)
            return ps.isEmpty ? nil : "Always Allow " + ps.map { "“\($0)”" }.joined(separator: ", ")
        case .run: return "Allow Runs in This Chat"
        case .network: return request.preview.domain.map { "Always Allow \($0)" }
        case .observe, .control: return request.preview.appName.map { "Always for \($0)" }
        default: return nil
        }
    }
}

/// One to-do row: a checkbox, the text, and (for the step in progress) a spinner and the elapsed time.
struct TodoRow: View {
    let todo: ToolContext.Todo
    var live = false
    var started: Date?

    var body: some View {
        HStack(spacing: 6) {
            switch todo.status {
            case "completed":
                Image(systemName: "checkmark.square.fill").foregroundStyle(MG.success)
            case "in_progress":
                if live { ProgressView().controlSize(.mini) }
                else { Image(systemName: "arrow.right.square").foregroundStyle(MG.accent) }
            default:
                Image(systemName: "square").foregroundStyle(MG.secondaryLabel)
            }
            if todo.status == "in_progress" {
                Text(todo.activeForm ?? todo.content).font(.mgFootnote.weight(.medium)).foregroundStyle(MG.label)
                if live, let started {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(" · \(max(0, Int(ctx.date.timeIntervalSince(started))))s")
                            .font(.mgFootnote).monospacedDigit().foregroundStyle(MG.secondaryLabel)
                    }
                }
            } else {
                Text(todo.content).font(.mgFootnote)
                    .strikethrough(todo.status == "completed")
                    .foregroundStyle(todo.status == "completed" ? MG.secondaryLabel : MG.label)
            }
        }
    }
}

/// The agent's to-do list, above the message field while it has one.
struct TodoListView: View {
    @Bindable var doc: ChatDocument

    var body: some View {
        let todos = doc.todos
        let done = todos.filter { $0.status == "completed" }.count
        let allDone = !todos.isEmpty && done == todos.count
        let current = todos.first { $0.status == "in_progress" }
        VStack(alignment: .leading, spacing: 3) {
            Button { doc.todosCollapsed.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: doc.todosCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    if allDone {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.success)
                        Text("All done").font(.mgFootnote.weight(.medium))
                    } else {
                        Text("Tasks").font(.mgFootnote.weight(.medium))
                    }
                    Text("\(done)/\(todos.count)").font(.mgFootnote).monospacedDigit().foregroundStyle(MG.secondaryLabel)
                    if doc.todosCollapsed, let current {
                        Text(current.activeForm ?? current.content).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !doc.todosCollapsed {
                ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                    TodoRow(todo: t, live: doc.isStreaming, started: doc.todoStepStarted?.content == t.content ? doc.todoStepStarted?.at : nil)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.fill))
    }
}

/// A `todo_write` call in the transcript: one line, click to see the list it wrote.
struct TodoUpdateRow: View {
    let call: ToolCall
    @State private var open = false

    var body: some View {
        let todos = TodoWriteTool.list(json: call.arguments)
        let done = todos.filter { $0.status == "completed" }.count
        VStack(alignment: .leading, spacing: 3) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").frame(width: 14)
                    Text("Updated tasks")
                    if !todos.isEmpty { Text("· \(done)/\(todos.count)").monospacedDigit() }
                    Spacer(minLength: 0)
                }
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(todos.enumerated()), id: \.offset) { _, t in TodoRow(todo: t) }
                }
                .padding(.leading, 22)
            }
        }
        .padding(.horizontal, 2)
    }
}


/// The permission mode (Ask / Auto-accept Edits / Plan / Bypass) under the composer's field, as in Claude Code;
/// ⇧⇥ in the field cycles the first three.
struct PermissionModeMenu: View {
    let doc: ChatDocument

    var allowed: String {
        ((doc.rules.edits ? ["edits"] : []) + doc.rules.commandPrefixes.map { "“\($0)”" } + (doc.rules.runs ? ["runs"] : []) + doc.rules.domains
            + doc.rules.observeApps.map { "\($0) (look)" } + doc.rules.controlApps.map { "\($0) (use)" })
            .joined(separator: ", ")
    }

    var body: some View {
        // The Studio agent has no modes: deletes ask, paid runs wait on the cost sheet, the rest just happens.
        if doc.isAgent && !doc.isStudio {
            MGMenuButton(kind: .plain) {
                // Auto mode needs a reviewer, which only coding chats set up.
                for m in PermissionMode.allCases where m != .auto || doc.isCoding {
                    MGMenuItem.button(m.title, checked: doc.mode == m) { doc.mode = m }
                }
                if doc.rules.edits || !doc.rules.commandPrefixes.isEmpty || doc.rules.runs || !doc.rules.domains.isEmpty
                    || !doc.rules.observeApps.isEmpty || !doc.rules.controlApps.isEmpty {
                    MGMenuItem.divider
                    MGMenuItem.header("Always allowed: " + allowed)
                    MGMenuItem.button("Forget Always-Allow Answers") {
                        doc.transcript.allowEdits = nil
                        doc.transcript.allowCommands = nil
                        doc.transcript.allowRuns = nil
                        doc.transcript.allowDomains = nil
                        doc.transcript.allowObserveApps = nil
                        doc.transcript.allowControlApps = nil
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: doc.mode == .bypass ? "exclamationmark.shield" : doc.mode == .plan ? "doc.text.magnifyingglass"
                          : doc.mode == .auto ? "checkmark.shield" : "lock.shield")
                    Text(doc.mode.title).lineLimit(1)
                }
                .font(.mgFootnote)
                .foregroundStyle(doc.mode == .bypass ? MG.warning : doc.mode == .ask ? MG.secondaryLabel : MG.accent)
            }
            .fixedSize()
            .mgHelp((doc.isGraphHelper ? helperDetail : doc.mode.detail) + " (⇧⇥ to switch)")
            .mgTestAnchor("permission-mode")
        }
    }

    var helperDetail: String {
        switch doc.mode {
        case .ask, .acceptEdits, .auto: return "Changes the workflow without asking (one undo step per reply); asks before each run."
        case .plan: return "Only looks at the workflow and explains; edits and runs are refused."
        case .bypass: return "Changes and runs the workflow without asking."
        }
    }
}

extension PermissionMode {
    /// The next mode for ⇧⇥: Ask → Auto-accept Edits → Auto → Plan → Ask (Bypass only from the menu; from it, back to
    /// Ask). Without `auto` (graph helpers: no reviewer) Auto is skipped.
    package func cycled(auto: Bool = true) -> PermissionMode {
        switch self {
        case .ask: return .acceptEdits
        case .acceptEdits: return auto ? .auto : .plan
        case .auto: return .plan
        case .plan, .bypass: return .ask
        }
    }
}

/// A line of a graph edit's result: a change (dot) or a note (valid / not runnable).
struct GraphChangeLabelStyle: LabelStyle {
    var note: Bool
    var warn: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon
                .font(.system(size: note ? 10 : 5))
                .foregroundStyle(warn ? MG.warning : note ? MG.success : MG.accent)
                .frame(width: 12)
            configuration.title
                .font(.mgFootnote)
                .foregroundStyle(note ? MG.secondaryLabel : MG.label)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// After a helper reply that changed the workflow: what changed, and Undo (the reply's one undo step).
package struct HelperUndoBar: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    package init(doc: ChatDocument) { self.doc = doc }

    package var body: some View {
        if !doc.isStreaming, let edit = doc.lastHelperEdit, let wf = model.host.helperWorkflowInfo(doc), wf.graph == edit.after {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.sparkles").foregroundStyle(MG.accent)
                Text(edit.changes.count == 1 ? "1 change to \(wf.name)" : "\(edit.changes.count) changes to \(wf.name)")
                    .font(.mgFootnote).lineLimit(1)
                    .mgHelp(edit.changes.joined(separator: "\n"))
                Spacer(minLength: 4)
                Button("Undo") { model.host.undoHelperEdit(doc) }
                    .buttonStyle(.mg(.bordered))
                    .controlSize(.small)
                    .mgHelp("Put the workflow back as it was before this reply (also Edit › Undo Graph Helper)")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(MG.accent.opacity(0.08))
        }
    }
}

/// An `ask_user` call: while it waits, the questions with their options (radio buttons or checkboxes) and an
/// "Other" field; once answered, one line per question ("Database: SQLite"), which opens to the questions.
struct QuestionCard: View {
    let doc: ChatDocument
    let call: ToolCall
    let result: ChatTurn?
    @State private var picked: [Int: Set<String>] = [:]
    @State private var other: [Int: String] = [:]
    @State private var open = false

    var questions: [UserQuestion] {
        (try? UserQuestion.parse(ToolArgs(json: call.arguments))) ?? []
    }
    var asking: Bool { doc.question?.callID == call.id }
    var status: String { doc.toolStatus(result) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if asking {
                form
            } else {
                summary
            }
        }
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.controlBackground))
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous), color: asking ? MG.accent : MG.border)
    }

    var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(questions.enumerated()), id: \.offset) { i, q in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let h = q.header, !h.isEmpty {
                            Text(h.uppercased()).font(.mgFootnote.weight(.semibold)).foregroundStyle(MG.accent)
                        }
                        if q.multiSelect { Text("Pick any").font(.mgFootnote).foregroundStyle(MG.secondaryLabel) }
                    }
                    Text(q.question).font(.mgCallout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    ForEach(q.options, id: \.self) { o in
                        option(o, question: i, multi: q.multiSelect)
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "pencil").foregroundStyle(MG.tertiaryLabel).frame(width: 16)
                        TextField("Other…", text: Binding(get: { other[i] ?? "" }, set: { other[i] = $0 }))
                            .textFieldStyle(.roundedBorder).font(.mgBody)
                            .onSubmit { send() }
                    }
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Skip") { doc.answerQuestion(nil) }  // no Esc shortcut, as for Deny
                    .buttonStyle(.mg(.bordered))
                Button("Send") { send() }
                    .buttonStyle(.mg(.prominent)).disabled(answers.allSatisfy(\.isEmpty))
            }
        }
        .padding(12)
    }

    func option(_ o: UserQuestion.Option, question i: Int, multi: Bool) -> some View {
        let on = picked[i]?.contains(o.label) == true
        return Button {
            var set = picked[i] ?? []
            if multi { if on { set.remove(o.label) } else { set.insert(o.label) } } else { set = on ? [] : [o.label] }
            picked[i] = set
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(on ? MG.accent : MG.secondaryLabel).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(o.label).font(.mgBody).foregroundStyle(MG.label)
                    if let d = o.description {
                        Text(d).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: MGRadius.sm, style: .continuous)
                .fill(on ? MG.accent.opacity(0.10) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var answers: [UserAnswer] {
        questions.indices.map { i in
            let order = questions[i].options.map(\.label).filter { picked[i]?.contains($0) == true }
            return UserAnswer(picked: order, other: other[i])
        }
    }

    func send() {
        let a = answers
        guard !a.allSatisfy(\.isEmpty) else { return }
        doc.answerQuestion(a)
    }

    var summary: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Group {
                        switch status {
                        case "running": MGSpinner().controlSize(.mini)
                        case "done": Image(systemName: "questionmark.bubble.fill").foregroundStyle(MG.accent)
                        default: Image(systemName: "xmark.circle.fill").foregroundStyle(MG.secondaryLabel)
                        }
                    }
                    Text(line).font(.mgCallout).lineLimit(open ? nil : 1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(MG.tertiaryLabel).rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                MGDivider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(questions.enumerated()), id: \.offset) { _, q in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(q.question).font(.mgFootnote.weight(.medium))
                            Text(q.options.map(\.label).joined(separator: " · ")).font(.mgFootnote)
                                .foregroundStyle(MG.secondaryLabel)
                        }
                    }
                    if let d = result?.toolDetail, status == "done" {
                        Text(d).font(.mgFootnote).foregroundStyle(MG.label).textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    var line: String {
        switch status {
        case "running": return questions.first?.question ?? "Asking…"
        case "done":
            let d = result?.toolDetail ?? ""
            return d == "Skipped" ? "Skipped: \(questions.first?.question ?? "")" : d.replacingOccurrences(of: "\n", with: " · ")
        default: return result?.text ?? "Not answered"
        }
    }
}

/// An `exit_plan` call: the plan, and while it waits for approval, the buttons that start it (in a mode) or keep
/// planning (with a note).
package struct PlanCard: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    let call: ToolCall
    let result: ChatTurn?

    @State private var expanded = false

    var plan: String { (try? ToolArgs(json: call.arguments).string("plan")) ?? "" }
    var asking: Bool { doc.plan?.callID == call.id }
    var status: String { doc.toolStatus(result) }

    /// A long plan's first lines, shown collapsed (nil: short enough to show whole). Only these are laid out, so a
    /// long plan doesn't slow the chat down.
    package static func collapsed(_ plan: String) -> (text: String, hidden: Int)? {
        CollapsedText.of(plan, overLines: 24, overChars: 2400, showLines: 14, showChars: 1400).map { ($0.text, $0.hidden) }
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Plan", systemImage: "doc.text.magnifyingglass")
                    .font(.mgFootnote.weight(.semibold)).foregroundStyle(MG.accent)
                Spacer(minLength: 0)
                if doc.isCoding {
                    Button { model.showPlan(doc, call.id) } label: {
                        Label("Open in Plans", systemImage: "sidebar.right").font(.mgFootnote)
                    }
                    .buttonStyle(.mg(.borderless))
                    .mgHelp("Show the plan in the side panel (it's saved with the chat)")
                }
            }
            let short = Self.collapsed(plan)
            if let short, !expanded {
                MarkdownView(text: short.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) {
                        LinearGradient(colors: [MG.controlBackground.opacity(0), MG.controlBackground],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 44)
                            .allowsHitTesting(false)
                    }
            } else {
                MarkdownView(text: plan)
            }
            if let short {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    Label(expanded ? "Show less" : "Show full plan (\(short.hidden) more lines)",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.mgFootnote)
                }
                .buttonStyle(.mg(.borderless))
                .mgTestAnchor("plan-expand:\(call.id)")
            }
            MGDivider()
            if asking {
                PlanAnswerControls(doc: doc)
            } else {
                HStack(spacing: 6) {
                    if status == "running" { MGSpinner().controlSize(.mini) }
                    Text(statusLine).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.controlBackground))
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous), color: asking ? MG.accent : MG.border)
    }

    var statusLine: String {
        if status == "running" { return "Waiting…" }
        return result?.toolDetail ?? result?.text ?? "Not answered"
    }
}

/// "Rewind to before this message?": the files that would be restored, and what to put back.
struct RewindCard: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument

    var message: String {
        let text = doc.rewindTarget.flatMap { doc.transcript.turn($0)?.text } ?? ""
        let one = text.replacingOccurrences(of: "\n", with: " ")
        return one.count > 60 ? String(one.prefix(60)) + "…" : one
    }

    var body: some View {
        let files = doc.rewindFiles
        VStack(alignment: .leading, spacing: 8) {
            Text("Rewind to before “\(message)”?").font(.mgCallout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if let files {
                if files.isEmpty {
                    Text("No file changes to undo.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("These files go back as they were:").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        ForEach(files.prefix(12), id: \.path) { f in
                            Text(relative(f)).font(.mgMono).lineLimit(1).truncationMode(.middle)
                        }
                        if files.count > 12 {
                            Text("and \(files.count - 12) more").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        }
                    }
                }
            } else {
                Text("Loading…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            Text("Changes made by commands aren't undone.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            HStack(spacing: 8) {
                Button("Rewind Files and Chat") { model.rewind(doc, files: true, chat: true) }
                    .buttonStyle(.mg(.prominent)).keyboardShortcut(.defaultAction)
                Button("Chat Only") { model.rewind(doc, files: false, chat: true) }.buttonStyle(.mg(.bordered))
                Button("Files Only") { model.rewind(doc, files: true, chat: false) }
                    .buttonStyle(.mg(.bordered)).disabled(files?.isEmpty ?? true)
                Spacer(minLength: 0)
                Button("Cancel") { doc.rewindTarget = nil; doc.rewindFiles = nil }
                    .buttonStyle(.mg(.bordered)).keyboardShortcut(.cancelAction)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.controlBackground))
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous), color: MG.accent)
    }

    func relative(_ url: URL) -> String {
        guard let root = doc.projectURL?.standardizedFileURL.path, url.path.hasPrefix(root + "/") else { return url.path }
        return String(url.path.dropFirst(root.count + 1))
    }
}

extension ChatDocument {
    /// The run a `flow` tool call started: remembered, else named in the call's result ("(run 1a2b3c4d)").
    @MainActor package func flowRunID(for call: ToolCall, result: ChatTurn?) -> String? {
        if let id = flowRunByCall[call.id] { return id }
        guard let t = result?.text, let r = t.range(of: "(run ") else { return nil }
        let id = t[r.upperBound...].prefix { $0 != ")" }
        return id.isEmpty ? nil : String(id)
    }
}

/// Approve (in a mode) or keep planning (with a note): the answer to a plan waiting for approval.
package struct PlanAnswerControls: View {
    let doc: ChatDocument
    @State private var note = ""

    package init(doc: ChatDocument) { self.doc = doc }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("Approve, Auto-accept Edits") { doc.answerPlan(.approve(.acceptEdits)) }
                    .buttonStyle(.mg(.prominent)).keyboardShortcut(.defaultAction)
                Button("Approve, Ask Each Time") { doc.answerPlan(.approve(.ask)) }.buttonStyle(.mg(.bordered))
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                TextField("Note for the agent (optional)", text: $note)
                    .textFieldStyle(.roundedBorder).font(.mgBody)
                    .onSubmit { keepPlanning() }
                Button("Keep Planning") { keepPlanning() }.buttonStyle(.mg(.bordered))
            }
        }
    }

    func keepPlanning() {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        doc.answerPlan(.keepPlanning(n.isEmpty ? nil : n))
    }
}
