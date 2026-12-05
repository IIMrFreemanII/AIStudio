import AppKit
import ChatKit
import LLMClient
import MGDesign
import NodesRemote
import SwiftUI

/// Settings › This Mac: the local GPU server, uv, llama.cpp and where the models live.
struct ThisMacSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var server = LocalServer.shared

    var body: some View {
        MGSection("This Mac") {
            MGFormRow("Local server") {
                HStack(spacing: 8) {
                    switch server.state {
                    case .failed(let message):
                        Text(message).font(.mgFootnote).foregroundStyle(MG.warning).lineLimit(3)
                    case .running(let port):
                        Text("Running on port \(port)").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    case .starting:
                        Text("Starting…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    case .stopped:
                        Text("Stopped").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    }
                    switch server.state {
                    case .stopped, .failed:
                        Button("Start") { Task { await server.start() } }
                            .buttonStyle(.mg(.bordered)).disabled(!server.available)
                    case .running:
                        Button("Restart") { Task { await server.restart() } }.buttonStyle(.mg(.bordered))
                        Button("Stop") { server.stop() }.buttonStyle(.mg(.bordered))
                    case .starting:
                        EmptyView()
                    }
                    Button("Show Log") { NSWorkspace.shared.open(server.logURL) }
                        .buttonStyle(.mg(.bordered))
                        .disabled(!FileManager.default.fileExists(atPath: server.logURL.path))
                }
            }
            MGFormRow("uv") {
                if let uv = server.uvPath {
                    Text(uv.path).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1).truncationMode(.middle)
                } else {
                    HStack(spacing: 8) {
                        Text("Not installed").foregroundStyle(MG.secondaryLabel)
                        Button("Get uv") {
                            if let url = URL(string: "https://docs.astral.sh/uv/getting-started/installation/") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.mg(.bordered))
                    }
                }
            }
            MGFormRow("llama.cpp") {
                HStack(spacing: 8) {
                    if let commit = server.llamaCommit, server.llamaServer != nil {
                        Text(String(commit.prefix(7))).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    } else {
                        Text("Not built").foregroundStyle(MG.secondaryLabel)
                    }
                    let script = Bundle.main.resourceURL?.appendingPathComponent("build-llama.sh")
                    let bundled = script.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                    Button("Build…") { if let script { Self.openInTerminal(script) } }
                        .buttonStyle(.mg(.bordered))
                        .disabled(!bundled)
                        .mgHelp(bundled ? "Opens Terminal and builds llama.cpp for this Mac"
                                        : "The build script isn't in this copy of the app")
                    Button("Check Again") { server.recheck() }.buttonStyle(.mg(.bordered))
                }
            }
            MGFormRow("Memory") {
                Text(memoryText).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            MGFormRow("Models folder") {
                HStack(spacing: 8) {
                    Text(server.modelsDir.path).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        .lineLimit(1).truncationMode(.middle)
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: server.modelsDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([server.modelsDir])
                    }
                    .buttonStyle(.mg(.bordered))
                }
            }
        } footer: {
            Text("Local models run with llama.cpp on this Mac's GPU and cost nothing. One runs at a time and stops after 5 idle minutes. Add them from Hugging Face GGUF links in the Models panel.")
        }
    }

    private var memoryText: String {
        guard let h = model.llm.listings[LocalMacSource.serverID]?.host else { return "—" }
        return String(format: "%@ · %.1f GB, %.1f GB for models", h.name, h.memoryGB, h.gpuGB)
    }

    /// A `.command` file that runs the build script in Terminal.
    static func openInTerminal(_ script: URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-build-llama.command")
        let quoted = script.path.replacingOccurrences(of: "'", with: "'\\''")
        let text = """
        #!/bin/zsh
        /bin/bash '\(quoted)'
        echo
        echo "Done. Return to AIStudio › Settings › This Mac and press Check Again."
        """
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            NSSound.beep()
        }
    }
}
