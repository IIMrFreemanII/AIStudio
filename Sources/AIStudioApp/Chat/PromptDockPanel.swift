import ChatKit
import MGDesign
import SwiftUI

/// A prompt chat docked beside the graph for one node (Engine Chat… in its inspector or builder sheet): its
/// model is the node's, and each try's Use in Node writes it into the node.
struct PromptDockPanel: View {
    @Environment(AppModel.self) private var model
    let doc: ChatDocument

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars").foregroundStyle(MG.accent)
                Text(doc.title).font(.mgHeadline).lineLimit(1)
                Spacer()
                Button { model.closePromptDock() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.mg(.icon))
                    .mgHelp("Close the engine chat (it stays in Prompt chats)")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            MGDivider()
            ChatView(doc: doc, compact: true).id(doc.id)
        }
        .background(MG.windowBackground)
        .mgTestAnchor("prompt-dock")
    }
}
