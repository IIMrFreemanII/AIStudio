import AIStudioLibrary
import MGDesign
import SwiftUI
import Objects3D
import StudioUI
import ChatKit

/// The 3D object workspace: chat | 3D view | object panel.
package struct Object3DView: View {
    @Environment(Objects3DModel.self) private var objects
    @Bindable var doc: Object3DDocument
    @State private var chatHidden = false
    @State private var renaming = false
    @State private var draftName = ""
    /// The pin whose note the panel should be editing (just added on the model).
    @State private var editingPin: UUID?
    @AppStorage(Objects3DModel.objectAskOverKey, store: AppDefaults.shared) private var askOver = Objects3DModel.objectAskOverDefault

    package init(doc: Object3DDocument) { self.doc = doc }

    package var body: some View {
        HStack(spacing: 0) {
            if !chatHidden, let chat = doc.chat {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "cube").foregroundStyle(MG.secondaryLabel)
                        Text("Agent").font(.mgHeadline)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    MGDivider()
                    // The chat drawn by MetalGraphics (MGChat's `ChatSurface`, in a host of its own).
                    if let surface = ChatSurfaceHosting.make?(chat) {
                        surface.id(chat.id)
                    } else {
                        Spacer()
                    }
                }
                .frame(width: 340)
                .mgTestAnchor("object3d-chat")
                MGDivider(vertical: true)
            }
            VStack(spacing: 0) {
                header
                MGDivider()
                Object3DViewer(doc: doc, editingPin: $editingPin)
                if let job = doc.job { jobBar(job) }
                if let error = doc.error { errorBar(error) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            MGDivider(vertical: true)
            Object3DPanel(doc: doc, editingPin: $editingPin)
                .frame(width: 300)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MG.contentBackground)
        .mgTestAnchor("object3d-view")
        .mgSheet("object3d-cost-gate", item: $doc.pendingGate) { gate in
            CostGateSheet(gate: gate, spent: doc.project.costSpent)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { chatHidden.toggle() } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(.mg(.icon))
                .mgHelp(chatHidden ? "Show the agent" : "Hide the agent")
            if renaming {
                TextField("Name", text: $draftName)
                    .textFieldStyle(MGTextFieldStyle())
                    .frame(maxWidth: 260)
                    .onSubmit { objects.renameObject3D(doc, to: draftName); renaming = false }
                    .onExitCommand { renaming = false }
            } else {
                Text(doc.project.name).font(.mgHeadline).lineLimit(1)
                    .contentShape(Rectangle())
                    .onTapGesture { draftName = doc.project.name; renaming = true }
                    .mgHelp("Click to rename")
            }
            Spacer()
            MGMenuButton(kind: .bordered) {
                for usd in ChatsModel.promptAskOverChoices {
                    MGMenuItem.button(ChatFacts.askTitle(usd), checked: usd == askOver) { askOver = usd }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "dollarsign.circle").foregroundStyle(MG.secondaryLabel)
                    Text(ChatFacts.askTitle(askOver)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
                }
            }
            .mgHelp("Jobs estimated under this run without a cost card; dearer ones still ask")
            .mgTestAnchor("object3d-ask-over")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func jobBar(_ job: Object3DJob) -> some View {
        HStack(spacing: 10) {
            MGSpinner()
            Text(job.title).font(.mgHeadline)
            if !job.detail.isEmpty {
                Text(job.detail).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer()
            Button("Stop") { objects.stopObjectJob(doc) }.buttonStyle(.mg(.bordered))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(MG.accent.opacity(0.08))
        .overlay(alignment: .top) { MGDivider() }
        .mgTestAnchor("object3d-job")
    }

    private func errorBar(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MG.warning)
            Text(message).font(.mgCallout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { doc.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.mg(.icon)).mgHelp("Dismiss")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(MG.warning.opacity(0.12))
        .overlay(alignment: .top) { MGDivider() }
        .mgTestAnchor("object3d-error")
    }
}
