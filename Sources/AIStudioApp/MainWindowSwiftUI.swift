import AIStudioLibrary
import AppKit
import ChatKit
import MGDesign
import SwiftUI
import Viewer3D

// The SwiftUI the main window's MetalGraphics tree (`MainWindow`) hosts until it moves (docs/
// metalgraphics-migration-plan.md, phase 5): a coding chat's side panel and expanded editor, a widget's card, a
// file's preview. This file imports SwiftUI only.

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
    /// The SwiftUI the window's tree still hosts (a coding chat's side panel and editor, widgets, a file's preview),
    /// with the app's environment. Their sheets and alerts go to the window's presenter, which ContentView draws over
    /// the whole window.
    static func install(model: AppModel, store: ModelStore) {
        func host<V: View>(_ view: V) -> NSView {
            NSHostingView(rootView: view
                .environment(model).environment(store).environment(model.presenter)
                .defaultAppStorage(MetalGraphicsPreview.appStorage)
                .mgRoot())
        }
        ChatSurfaceHosting.make3D = { url in AnyView(Model3DFileHostView(url: url).id(url)) }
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
    }
}

// The Studio agent's port is ChatKit's, a SwiftUI module: the MetalGraphics bridge reaches it through these.
extension AppModel {
    var studioAgentWorking: Bool { studio.isWorking }
    func toggleStudioAgentPanel() { studio.toggle() }
}
