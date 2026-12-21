import AIStudioLibrary
import Agent
import AppKit
import LLMClient
import MGDesign
import SwiftUI
import UniformTypeIdentifiers

/// The MetalGraphics chat inside a SwiftUI view (the 3D object's workspace): set by the app; nil while the chat flag is
/// off, or the chat has no surface.
@MainActor
package enum ChatSurfaceHosting {
    package static var make: ((ChatDocument) -> AnyView?)?
}

/// A chat tab: the model and its GPU at the top, the conversation, and the message field.
package struct ChatView: View {
    @Environment(ChatsModel.self) private var model
    let doc: ChatDocument
    /// Docked next to the graph (the graph helper): a narrower, two-row header.
    var compact = false
    /// False while kept built but hidden behind the chat in front (see the app's `keptChats`).
    var inFront = true
    /// Each side pane's width (`SidePanelWidths`), as JSON: a terminal or a page wants more room than Plans.
    @AppStorage("sidePanelWidths", store: AppDefaults.shared) private var paneWidths = ""

    package init(doc: ChatDocument, compact: Bool = false, inFront: Bool = true) {
        self.doc = doc
        self.compact = compact
        self.inFront = inFront
    }

    /// Coding chats: a suggested ```bash command's Run button runs it in the chat's terminal.
    private var runCommand: (@MainActor (String) -> Void)? {
        guard doc.isCoding else { return nil }
        let model = model, doc = doc
        return { command in model.runInTerminal(doc, command) }
    }

    package var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ChatHeader(doc: doc, compact: compact)
                MGDivider()
                if doc.isAgent && doc.mode == .bypass {
                    Label(doc.isGraphHelper ? "Bypass Permissions: the helper edits and runs the workflow without asking."
                          : "Bypass Permissions: the agent edits files and runs commands in \(doc.projectURL?.lastPathComponent ?? "the project") without asking.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.mgFootnote).foregroundStyle(MG.warning)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MG.warning.opacity(0.12))
                }
                if doc.isGraphHelper { HelperUndoBar(doc: doc) }
                if doc.isPrompt { PromptChatBar(doc: doc) }
                if doc.isCoding && doc.editorExpanded && doc.openFiles.list.active != nil {
                    FileEditorArea(doc: doc, expanded: true)
                } else if doc.transcript.turns.isEmpty {
                    ChatEmptyState(doc: doc)
                } else {
                    ChatTranscriptView(doc: doc)
                }
                if let kind = doc.uiAccessNeeded { UIAccessCard(doc: doc, kind: kind) }
                if let gate = doc.costGate { CostGateCard(doc: doc, gate: gate).id(gate.id) }
                model.host.featureComposerBar(doc)
                ChatComposer(doc: doc, inFront: inFront)
            }
            .frame(maxWidth: .infinity)
            if doc.isCoding && !compact {
                if let pane = doc.sidePanel {
                    let width = SidePanelWidths.binding($paneWidths, pane)
                    MGDivider(vertical: true, gap: true)
                    CodingSidePanel(doc: doc)
                        .frame(width: width.wrappedValue)
                        .overlay(alignment: .leading) { MGResizeHandle(width: width, range: SidePanelWidths.range).offset(x: -3) }
                }
                MGDivider(vertical: true)
                SidePanelRail(doc: doc)
            }
        }
        .background(MG.windowBackground)
        .environment(\.openURL, OpenURLAction { url in
            model.openChatLink(url, in: doc) ? .handled : .systemAction
        })
        .environment(\.chatFiles, ChatFilesContext(index: doc.isCoding ? doc.fileIndex : nil,
                                                   folder: model.chatStore.filesFolder(doc.id), root: doc.projectURL))
        .environment(\.chatRunCommand, runCommand)
        .onAppear { ChatQuoting.visibleChats += 1 }
        .onDisappear { ChatQuoting.visibleChats -= 1 }
        .onReceive(NotificationCenter.default.publisher(for: ChatQuoting.notification)) { note in
            guard let text = note.object as? String, inFront || compact else { return }
            // Several chats may be on screen (a tab and a docked helper): the one holding the passage takes it, else
            // the one in front.
            let holds = doc.transcript.turns.contains { $0.text.contains(text) || ($0.toolDetail ?? "").contains(text) }
            if holds || (model.activeChat === doc && !compact) { model.quoteSelection(doc, text) }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in model.attach([url], to: doc) }
                }
            }
            return !providers.isEmpty
        }
        .task { await model.llm.refreshAll() }
        .task(id: doc.id) {
            model.refreshGitSoon(doc)
            model.refreshCodeGraph(doc)
            model.refreshProjectFiles(doc)  // also for links to files in replies
            if inFront { model.host.chatShown(doc) }
        }
        .onChange(of: inFront) { _, on in
            // Back in front (it was kept built): as a fresh view would, look at the repository again.
            if on {
                model.refreshGitSoon(doc)
                model.refreshCodeGraph(doc)
                model.refreshProjectFiles(doc)
                model.host.chatShown(doc)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard inFront || compact else { return }
            model.refreshGitSoon(doc)
            model.refreshCodeGraph(doc)  // picks up edits made in other apps
            model.refreshProjectFiles(doc)
            model.checkOpenFiles(doc)
            doc.filesRevision += 1
            if inFront { model.host.chatShown(doc) }
        }
        .task(id: doc.git?.pr.map { "\($0.number)-\($0.pending)" }) {
            // Checks are running: look again every 30 seconds.
            while (doc.git?.pr?.pending ?? 0) > 0 {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { break }
                await model.refreshGit(doc)
            }
        }
        .mgSheet("create-pr-\(doc.id)", item: Binding(get: { doc.prSheet }, set: { doc.prSheet = $0 })) { _ in
            CreatePRSheet(doc: doc).environment(model)
        }
    }
}
