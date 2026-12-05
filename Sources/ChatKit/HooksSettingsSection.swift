import Agent
import MGDesign
import SwiftUI

/// Settings: the hooks agents run (the app's `settings.json`, and the front coding chat's project files), and the
/// ones that ran lately.
struct HooksSettingsSection: View {
    @Environment(ChatsModel.self) private var model
    @State private var enabled = true
    /// Redraws after a trust change (it lives in UserDefaults) and when a hook runs.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let app = HookSet.load(root: nil, includeProject: false)
        let projectFiles = projectRoot.map { root in HookSet.projectFiles(root).map { ($0, HookSet.parse($0)) } }
        let projectHooks = projectFiles?.flatMap { $0.1.hooks } ?? []
        let trusted = projectRoot.map { model.hookTrust.isTrusted($0) } ?? true
        VStack(alignment: .leading, spacing: 6) {
            MGFormRow("Hooks") {
                Toggle("Run hooks", isOn: Binding(get: { enabled }, set: { on in
                    enabled = on
                    model.hooksEnabled = on
                }))
            }
            if enabled {
                if app.hooks.isEmpty, app.errors.isEmpty {
                    Text("No app hooks yet.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                ForEach(Array(app.hooks.enumerated()), id: \.offset) { row($0.element, trusted: true) }
                errors(app.errors)
                if let root = projectRoot {
                    Text("Project: \(root.lastPathComponent)").font(.mgCallout).padding(.top, 4)
                    ForEach(Array(projectHooks.enumerated()), id: \.offset) { row($0.element, trusted: trusted) }
                    errors(Dictionary(uniqueKeysWithValues: (projectFiles ?? []).compactMap { f, r in
                        r.error.map { (HookSet.label(f), $0) }
                    }))
                    if projectHooks.isEmpty {
                        Text("This project has no hooks.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    }
                    if !projectHooks.isEmpty, !trusted {
                        Text("These hooks run commands on this Mac and don't run until you trust the project.")
                            .font(.mgFootnote).foregroundStyle(MG.warning)
                    }
                }
                HStack(spacing: 8) {
                    Button("Open settings.json") { model.openHooksFile() }.buttonStyle(.mg(.bordered))
                    if let root = projectRoot, !projectHooks.isEmpty, !trusted {
                        Button("Trust Project") {
                            model.hookTrust.trust(root)
                            tick += 1
                        }
                        .buttonStyle(.mg(.bordered))
                        .mgHelp("Let this project's hooks run: they can run programs on this Mac")
                    }
                }
                recent
            }
            Text("Hooks run your commands when the agent uses a tool, when you send a message, when it stops, and when a chat starts. They use Claude Code's format: .claude/settings.json in a project (after you trust it) and AIStudio's settings.json for every agent chat. Exit code 2 blocks the step and sends your message to the agent.")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
        }
        .task {
            var seen = HookLog.shared.counter
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let now = HookLog.shared.counter
                if now != seen {
                    seen = now
                    tick += 1
                }
            }
        }
        .onAppear { enabled = model.hooksEnabled }
    }

    /// The front chat's project, when it is a coding chat.
    private var projectRoot: URL? {
        guard let doc = model.activeChat, doc.isCoding else { return nil }
        return doc.projectURL
    }

    @ViewBuilder private var recent: some View {
        let entries = Array(HookLog.shared.entries.prefix(20))
        if !entries.isEmpty {
            Text("Recent runs").font(.mgCallout).padding(.top, 4)
            ForEach(entries) { e in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(e.date, style: .time).foregroundStyle(MG.secondaryLabel)
                    Text(e.event.rawValue)
                    Text(e.command.count > 60 ? String(e.command.prefix(60)) + "…" : e.command).lineLimit(1)
                    Text(e.timedOut ? "timed out" : "exit \(e.exitCode)")
                        .foregroundStyle(e.timedOut || e.exitCode != 0 ? MG.warning : MG.success)
                    Text(String(format: "%.1f s", e.seconds)).foregroundStyle(MG.secondaryLabel)
                    if !e.stderr.isEmpty { Text(e.stderr).foregroundStyle(MG.secondaryLabel).lineLimit(1) }
                }
                .font(.mgFootnote)
            }
        }
    }

    @ViewBuilder private func errors(_ errors: [String: String]) -> some View {
        ForEach(errors.keys.sorted(), id: \.self) { file in
            Text("\(file): \(errors[file] ?? "")").font(.mgFootnote).foregroundStyle(MG.destructive).textSelection(.enabled)
        }
    }

    private func row(_ h: HookCommand, trusted: Bool) -> some View {
        HStack(spacing: 8) {
            Text("\(h.event.rawValue) · \(h.matcher.isEmpty ? "*" : h.matcher) → \(h.command)")
                .font(.mgFootnote).lineLimit(2).textSelection(.enabled)
                .foregroundStyle(trusted ? MG.label : MG.secondaryLabel)
            Spacer(minLength: 0)
            Text(h.source.lastPathComponent).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            if !trusted { Text("Not trusted").font(.mgFootnote).foregroundStyle(MG.warning) }
        }
    }
}
