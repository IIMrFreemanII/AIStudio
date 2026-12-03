import AIStudioLibrary
import MGDesign
import SwiftUI

/// The object's view pictures (front, left, back, right) and the Multi-view switch.
package struct Object3DViewsSection: View {
    @Environment(Objects3DModel.self) private var model
    package let doc: Object3DDocument
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6, alignment: .top), count: 4)

    package var body: some View {
        VStack(alignment: .leading, spacing: MGSpace.sm) {
            Text("VIEWS").font(.mg(size: 11, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
            Toggle("Multi-view", isOn: Binding(get: { doc.project.multiView },
                                               set: { model.setMultiView($0, in: doc) }))
                .toggleStyle(MGCheckboxStyle())
                .mgHelp("Make 3D and Redo Texture send the side views (Hunyuan3D-2mv)")
                .mgTestAnchor("object3d-multiview")
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(Object3DViewSide.allCases) { side in slot(side) }
            }
            Text("Front, left, back and right pictures of the object. Left shows its profile facing left.")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            Object3DMakeViewsButton(doc: doc)
        }
        .mgTestAnchor("object3d-views")
    }

    private func choose(_ side: Object3DViewSide) {
        if let url = Object3DFiles.pickImages(multiple: false).first { model.setOwnView(url, side: side, in: doc) }
    }

    private func slot(_ side: Object3DViewSide) -> some View {
        let view = doc.project.view(side)
        return VStack(spacing: 3) {
            Group {
                if let view {
                    Object3DPictureTile(url: doc.url(view.file))
                } else {
                    let shape = RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous)
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .background(shape.fill(MG.fill))
                        .overlay(shape.stroke(MG.border, style: StrokeStyle(lineWidth: 0.5, dash: [3, 3])))
                        .overlay { Image(systemName: "plus").foregroundStyle(MG.tertiaryLabel) }
                        .contentShape(shape)
                        .onTapGesture { choose(side) }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                Self.handleDrop(providers) { url in model.setOwnView(url, side: side, in: doc) }
            }
            .mgContextMenu {
                MGMenuItem.button("Choose Picture…") { choose(side) }
                if side == .front {
                    MGMenuItem.button("Use Concept", enabled: doc.project.concept != nil) { model.useConceptAsFront(doc) }
                }
                if let view {
                    MGMenuItem.button("Show in Finder") { Object3DFiles.reveal(doc.url(view.file)) }
                    MGMenuItem.divider
                    MGMenuItem.button("Remove", destructive: true) { model.removeView(side, from: doc) }
                }
            }
            Text(side.title).font(.mgFootnote)
            if let view {
                Text(view.method.title).font(.mg(size: 10)).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
        }
        .mgTestAnchor("object3d-view:\(side.rawValue)")
    }

    /// Hands the first dropped picture's URL to `use`.
    private static func handleDrop(_ providers: [NSItemProvider], use: @escaping @MainActor (URL) -> Void) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url, Object3DFiles.isImage(url) else { return }
            Task { @MainActor in use(url) }
        }
        return true
    }
}

/// "Make Views…": a button with the model and sides in a popover.
package struct Object3DMakeViewsButton: View {
    @Environment(Objects3DModel.self) private var model
    package let doc: Object3DDocument
    @State private var show = false

    package var body: some View {
        Button("Make Views…") { show.toggle() }
            .buttonStyle(.mg(.bordered))
            .disabled(doc.isBusy || model.viewSource(doc) == nil)
            .mgPopover(isPresented: $show, size: CGSize(width: 260, height: 210)) {
                Object3DMakeViewsForm(doc: doc) { show = false }.environment(model)
            }
            .mgTestAnchor("object3d-make-views")
    }
}

private struct Object3DMakeViewsForm: View {
    @Environment(Objects3DModel.self) private var model
    let doc: Object3DDocument
    let done: () -> Void
    @State private var method = Object3DViewMethod.qwen
    @State private var sides: Set<Object3DViewSide> = [.left, .back, .right]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Make views").font(.mgHeadline)
            HStack(spacing: 8) {
                Text("Model").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 60, alignment: .leading)
                MGMenuButton(kind: .bordered) {
                    for m in [Object3DViewMethod.qwen, .h3Image, .mvAdapter] {
                        MGMenuItem.button(m.title, checked: method == m) { method = m }
                    }
                } label: { Text(method.title).frame(width: 110, alignment: .leading) }
            }
            HStack(spacing: 10) {
                ForEach(Object3DViewSide.allCases) { side in
                    Toggle(side.title, isOn: Binding(
                        get: { sides.contains(side) },
                        set: { if $0 { sides.insert(side) } else { sides.remove(side) } }))
                        .toggleStyle(MGCheckboxStyle())
                }
            }
            Text("From the chosen concept (or the first reference).")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Make") {
                    model.makeViews(doc, method: method, sides: Object3DViewSide.allCases.filter { sides.contains($0) })
                    done()
                }
                .buttonStyle(.mg(.prominent))
                .disabled(sides.isEmpty || doc.isBusy)
            }
        }
        .padding(16)
    }
}
