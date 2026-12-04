import AppKit
import ClaudeEngine
import MGDesign
import NodesRemote
import SwiftUI

/// Settings › Claude: the `claude` CLI, the subscription token, and how to get one.
struct ClaudeSettingsSection: View {
    @State private var cli: URL? = ClaudeCode.cli
    @State private var version: String?
    @State private var outdated = false
    @State private var token = ""
    @State private var saved = SavedToken.claude.isSaved

    var body: some View {
        MGSection("Claude") {
            MGFormRow("Claude Code") {
                if let cli {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(cli.path).font(.mgFootnote).lineLimit(1).truncationMode(.middle)
                        if let version {
                            Text(outdated ? "\(version): too old, Claude chats need \(ClaudeCode.minimumVersion) or newer"
                                          : version)
                                .font(.mgFootnote).foregroundStyle(outdated ? MG.warning : MG.secondaryLabel)
                        }
                        if outdated {
                            HStack(spacing: 8) {
                                Button("Update Claude Code…") { Self.openInTerminal(cli, "update", then: "Reopen Settings › Claude to check the new version.") }
                                    .buttonStyle(.mg(.bordered))
                                    .mgHelp("Opens Terminal and runs “claude update”")
                                Button("Check Again") { Task { await check() } }.buttonStyle(.mg(.bordered))
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("Not installed").foregroundStyle(MG.secondaryLabel)
                        Button("Get Claude Code") {
                            if let url = URL(string: "https://claude.com/claude-code") { NSWorkspace.shared.open(url) }
                        }
                        .buttonStyle(.mg(.bordered))
                    }
                }
            }
            MGFormRow("Subscription token") {
                HStack(spacing: 8) {
                    Text(saved ? "Saved" : "Not saved").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    SecureField("Paste the token", text: $token).frame(maxWidth: 220)
                    Button("Save") {
                        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        SavedToken.claude.save(t)
                        token = ""
                        saved = SavedToken.claude.isSaved
                    }
                    .buttonStyle(.mg(.bordered))
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if saved {
                        Button("Remove") {
                            SavedToken.claude.delete()
                            saved = SavedToken.claude.isSaved
                        }
                        .buttonStyle(.mg(.bordered))
                    }
                }
            }
            MGFormRow("") {
                Button("Get a Token…") {
                    if let cli { Self.openInTerminal(cli, "setup-token", then: "Copy the token above into AIStudio › Settings › Claude.") }
                }
                    .buttonStyle(.mg(.bordered))
                    .disabled(cli == nil)
                    .mgHelp("Opens Terminal and runs “claude setup-token”; paste the token it prints here")
            }
        } footer: {
            Text("Uses your Claude Pro or Max plan through Claude Code, running in the background. Claude chats keep their sessions in AIStudio's own folder, not in your Claude Code history. Claude uses only AIStudio's tools, and each chat's permission mode decides what runs. Helpers in a Claude chat use Haiku.")
        }
        .task { await check() }
    }

    /// Reads the CLI's version again (off the main thread) and whether it's too old.
    private func check() async {
        cli = ClaudeCode.cli
        guard cli != nil else { version = nil; outdated = false; return }
        let (v, problem) = await Task.detached { () -> (String?, Bool) in
            ClaudeCode.recheckVersion()
            return (ClaudeCode.installedVersion(), ClaudeCode.versionProblem() != nil)
        }.value
        version = v
        outdated = problem
    }

    /// A `.command` file that runs `claude <command>` in Terminal, then prints a hint.
    static func openInTerminal(_ cli: URL, _ command: String, then hint: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-claude-\(command).command")
        let quoted = cli.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/zsh
        '\(quoted)' \(command)
        echo
        echo "\(hint)"
        """
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            NSSound.beep()
        }
    }
}
