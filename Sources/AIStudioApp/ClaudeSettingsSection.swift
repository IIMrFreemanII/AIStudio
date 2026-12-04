import AppKit
import ClaudeEngine
import MGDesign
import NodesRemote
import SwiftUI

/// Settings › Claude: the `claude` CLI, the subscription token, and how to get one.
struct ClaudeSettingsSection: View {
    @State private var cli: URL? = ClaudeCode.cli
    @State private var version: String?
    @State private var token = ""
    @State private var saved = SavedToken.claude.isSaved

    var body: some View {
        MGSection("Claude") {
            MGFormRow("Claude Code") {
                if let cli {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(cli.path).font(.mgFootnote).lineLimit(1).truncationMode(.middle)
                        if let version { Text(version).font(.mgFootnote).foregroundStyle(MG.secondaryLabel) }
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
                Button("Get a Token…") { if let cli { Self.openSetupToken(cli) } }
                    .buttonStyle(.mg(.bordered))
                    .disabled(cli == nil)
                    .mgHelp("Opens Terminal and runs “claude setup-token”; paste the token it prints here")
            }
        } footer: {
            Text("Uses your Claude Pro or Max plan through Claude Code, running in the background. Claude chats keep their sessions in AIStudio's own folder, not in your Claude Code history. Claude uses only AIStudio's tools, and each chat's permission mode decides what runs. Helpers in a Claude chat use Haiku.")
        }
        .task {
            cli = ClaudeCode.cli
            guard let cli else { return }
            version = await Task.detached { Self.readVersion(cli) }.value
        }
    }

    /// The first line `<cli> --version` prints.
    nonisolated static func readVersion(_ cli: URL) -> String? {
        let p = Process()
        p.executableURL = cli
        p.arguments = ["--version"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first
        return line.map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    /// A `.command` file that runs `setup-token` in Terminal.
    static func openSetupToken(_ cli: URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-claude-setup-token.command")
        let quoted = cli.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/zsh
        '\(quoted)' setup-token
        echo
        echo "Copy the token above into AIStudio › Settings › Claude."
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
