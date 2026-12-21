import AIStudioLibrary
import AppKit
import ChatKit
import MGDesign
import Objects3D
import Object3DChats
import SwiftUI

// The SwiftUI the main window's MetalGraphics tree (`MainWindow`) hosts until it moves (docs/
// metalgraphics-migration-plan.md, phase 4.7): what is in front instead of the workflow, the Graph Helper, and the
// SwiftUI sidebar panels. This file imports SwiftUI only.

/// What is in front instead of the workflow, the welcome page and a movie (the tree draws those): a 3D object, or a chat (the chat in front and
/// the last few used stay built, hidden: going back to one shows it at once).
struct MainCentre: View {
    @Environment(AppModel.self) private var model
    /// The chats are the window tree's (MGChat) while the chat flag is on.
    @AppStorage(ChatBridge.flagKey, store: AppDefaults.shared) private var treeChats = false

    var body: some View {
        Group {
            if let object = model.activeObject {
                Object3DView(doc: object).id(object.id)
            } else if model.activeChat != nil, !treeChats {
                ZStack {
                    ForEach(model.keptChats) { chat in
                        let on = chat.id == model.activeChatID
                        ChatView(doc: chat, inFront: on)
                            .opacity(on ? 1 : 0)
                            .allowsHitTesting(on)
                            .disabled(!on)
                            .accessibilityHidden(!on)
                            .zIndex(on ? 1 : 0)
                    }
                }
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MG.windowBackground)
    }
}

/// The column beside the canvas: the prompt dock of this workflow, else the Graph Helper.
struct MainHelper: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ChatBridge.flagKey, store: AppDefaults.shared) private var treeChats = false

    var body: some View {
        Group {
            if treeChats {
                Color.clear
            } else if let dock = model.promptDock, dock.workflowID == model.activeTabID {
                PromptDockPanel(doc: dock)
            } else {
                HelperPanel(doc: model.active).id(model.activeTabID)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The sidebar's SwiftUI panel: 3D Objects (Movies is MGStudios', Sessions and Servers MGChat's, in the window's tree).
struct MainSidebarPanel: View {
    @AppStorage("sidebarPanel", store: AppDefaults.shared) private var panelRaw = SidebarPanel.workflows.rawValue

    var body: some View {
        Group {
            switch SidebarPanel(rawValue: panelRaw) ?? .workflows {
            case .objects: Objects3DPanel()
            default: Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A 3D result in the results pane: the SwiftUI viewer over the front tab's shown model.
struct MainResult3D: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let doc = model.active
        Group {
            if doc.previewImage == nil, let url = doc.displayedMediaURL, doc.displayedMediaKind == .model3d {
                MediaCanvas(url: url, kind: .model3d).id(url)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A 3D result in the viewer: the SwiftUI viewer over it.
struct MainViewer3D: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let r = model.viewerResult, r.kind == .model3d, let url = r.url {
                MediaCanvas(url: url, kind: .model3d).id(url)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A coding chat's side panel and its rail, beside the MetalGraphics chat (as `ChatView` drew them).
struct ChatSideColumn: View {
    @Environment(AppModel.self) private var model
    let doc: ChatDocument
    @AppStorage("sidePanelWidths", store: AppDefaults.shared) private var paneWidths = ""

    var body: some View {
        HStack(spacing: 0) {
            if let pane = doc.sidePanel {
                let width = SidePanelWidths.binding($paneWidths, pane)
                CodingSidePanel(doc: doc)
                    .frame(width: width.wrappedValue)
                    .overlay(alignment: .leading) { MGResizeHandle(width: width, range: SidePanelWidths.range).offset(x: -3) }
            }
            MGDivider(vertical: true)
            SidePanelRail(doc: doc)
        }
        .frame(maxHeight: .infinity)
        .background(MG.windowBackground)
        .environment(model.chatsModel)
        .environment(\.openURL, OpenURLAction { url in
            model.chatsModel.openChatLink(url, in: doc) ? .handled : .systemAction
        })
        .environment(\.chatFiles, ChatFilesContext(index: doc.fileIndex, folder: model.chatsModel.chatStore.filesFolder(doc.id), root: doc.projectURL))
    }
}

/// A live widget's card in the MetalGraphics chat: SwiftUI's `WidgetCard`, its call and result read from the chat.
struct ChatWidgetCardHost: View {
    @Environment(AppModel.self) private var model
    let doc: ChatDocument
    let callID: String

    var body: some View {
        let turns = doc.transcript.turns
        if let turn = turns.first(where: { $0.toolCalls.contains { $0.id == callID } }),
           let call = turn.toolCalls.first(where: { $0.id == callID }) {
            WidgetCard(doc: doc, call: call, result: turns.first { $0.toolCallID == callID }, live: doc.liveTurnID == turn.id)
                .environment(model.chatsModel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A hosting view that tells the MetalGraphics row its height as the SwiftUI content's changes (a widget's page).
final class ChatSizedHostingView<Content: View>: NSHostingView<Content> {
    var onHeight: ((CGFloat) -> Void)?
    private var reported: CGFloat = -1

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        DispatchQueue.main.async { [weak self] in self?.report() }
    }

    override func layout() {
        super.layout()
        self.report()
    }

    private func report() {
        let h = self.fittingSize.height
        guard h > 0, abs(h - self.reported) > 0.5 else { return }
        self.reported = h
        self.onHeight?(h)
    }
}

@MainActor
enum MainWindowHosting {
    /// The three hosting views, with the app's environment. Their sheets and alerts go to the window's presenter,
    /// which ContentView draws over the whole window.
    static func views(model: AppModel, store: ModelStore) -> (centre: NSView, helper: NSView, sidebar: NSView, result3D: NSView, viewer3D: NSView) {
        func host<V: View>(_ view: V) -> NSView {
            NSHostingView(rootView: view
                .environment(model).environment(store).environment(model.presenter)
                .defaultAppStorage(MetalGraphicsPreview.appStorage)
                .mgRoot())
        }
        // A coding chat's side panel and its expanded editor, in the MetalGraphics chat (still SwiftUI until 5.5).
        ChatBridge.makeSide = { model, doc in host(ChatSideColumn(doc: doc)) }
        ChatBridge.makeEditor = { model, doc in host(FileEditorArea(doc: doc, expanded: true).environment(model.chatsModel)) }
        ChatSurfaceHosting.make = { doc in ChatBridge.isOn ? AnyView(ChatSurfaceHostView(doc: doc).environment(model)) : nil }
        ChatBridge.makePreview = { model, url, title in
            host(FilePreview(url: url, title: title, onClose: { model.chatViewer = nil }, dark: true).environment(model.chatsModel))
        }
        ChatParts.makeWidget = { model, doc, callID, nativeHost in
            let view = ChatSizedHostingView(rootView: ChatWidgetCardHost(doc: doc, callID: callID)
                .environment(model).environment(store).environment(model.presenter)
                .defaultAppStorage(MetalGraphicsPreview.appStorage).mgRoot())
            view.onHeight = { [weak nativeHost] h in nativeHost?.setContentSize(CGSize(width: 600, height: h)) }
            return view
        }
        return (host(MainCentre()), host(MainHelper()), host(MainSidebarPanel()), host(MainResult3D()), host(MainViewer3D()))
    }
}

// The Studio agent's port is ChatKit's, a SwiftUI module: the MetalGraphics bridge reaches it through these.
extension AppModel {
    var studioAgentWorking: Bool { studio.isWorking }
    func toggleStudioAgentPanel() { studio.toggle() }
}
