import AIStudioLibrary
import AppKit
import MGDesign
import SwiftUI

/// The sidebar's 3D Objects panel: every saved object, newest change first; open ones are marked.
package struct Objects3DPanel: View {
    @Environment(Objects3DModel.self) private var model
    @State private var confirmDelete: Object3DSummary?
    package init() {}

    package var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "3D Objects") {
                Button { model.newObject3D() } label: { Image(systemName: "plus") }
                    .mgHelp("New 3D object")
                    .mgTestAnchor("objects-new")
                Button { NSWorkspace.shared.open(model.host.library.objects) } label: { Image(systemName: "arrow.up.forward.app") }
                    .mgHelp("Open the 3D objects folder in Finder")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if model.objectSummaries.isEmpty {
                        Text("Model one object from a description, a picture or a GLB: concepts, versions and game-ready exports. Press + to start.")
                            .font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                            .padding(.horizontal, 16).padding(.vertical, 6)
                    }
                    ForEach(model.objectSummaries) { o in row(o) }
                }
                .padding(.bottom, 8)
            }
            .mgScrollIndicators()
        }
        .onAppear { model.reloadObjects() }
        .mgAlert("Move “\(confirmDelete?.name ?? "")” to the Trash?",
                 isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                 message: "Its pictures and every version go with it.") {
            [.cancel(), .destructive("Move to Trash") { if let o = confirmDelete { model.deleteObject3D(o.id) } }]
        }
    }

    private func row(_ o: Object3DSummary) -> some View {
        let open = model.objects.contains { $0.id == o.id }
        let active = model.activeObjectID == o.id
        return HStack(spacing: 6) {
            Image(systemName: "cube").foregroundStyle(active ? MG.accent : MG.secondaryLabel)
            VStack(alignment: .leading, spacing: 1) {
                Text(o.name).lineLimit(1)
                Text(o.versions == 0 ? "No model yet" : "\(o.versions) version\(o.versions == 1 ? "" : "s")")
                    .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            }
            Spacer()
            if open {
                Circle().fill(active ? MG.accent : MG.tertiaryLabel).frame(width: 6, height: 6).mgHelp("Open")
            }
        }
        .mgRow(selected: active, height: 38, indent: 16)
        .contentShape(Rectangle())
        .onTapGesture { model.openObject3D(o.id) }
        .mgTestAnchor("object-row:\(o.name)")
        .mgContextMenu {
            MGMenuItem.button("Open") { model.openObject3D(o.id) }
            if open { MGMenuItem.button("Close") { model.closeObject3D(o.id) } }
            MGMenuItem.divider
            MGMenuItem.button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([model.objectStore.file(o.id)])
            }
            MGMenuItem.button("Move to Trash…", destructive: true) { confirmDelete = o }
        }
    }
}
