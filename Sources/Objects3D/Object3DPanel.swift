import AIStudioLibrary
import AppKit
import ImageIO
import MGDesign
import MovieCore
import SwiftUI
import Viewer3D

/// The right panel: about, pictures, versions, properties and pins.
package struct Object3DPanel: View {
    @Environment(Objects3DModel.self) private var model
    @Bindable package var doc: Object3DDocument
    @Binding package var editingPin: UUID?
    package init(doc: Object3DDocument, editingPin: Binding<UUID?>) { self.doc = doc; _editingPin = editingPin }

    private var current: Object3DVersion? { doc.project.currentVersion }
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    package var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                about
                references
                concepts
                Object3DViewsSection(doc: doc)
                if !doc.project.versions.isEmpty { versions }
                if let v = current {
                    properties(v)
                    pins(v)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .mgScrollIndicators()
        .background(MG.groupedBackground)
        .mgTestAnchor("object3d-panel")
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: MGSpace.sm) {
            Text(title.uppercased()).font(.mg(size: 11, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
            content()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: sections

    private var about: some View {
        section("About") {
            TextField("What is it? e.g. a weathered wooden treasure chest, game prop", text: $doc.project.brief, axis: .vertical)
                .textFieldStyle(MGTextFieldStyle())
                .lineLimit(3...6)
            if doc.project.costSpent > 0 {
                note("Spent so far: \(CostEstimate.format(doc.project.costSpent))")
            }
        }
    }

    private var references: some View {
        section("References") {
            if doc.project.references.isEmpty {
                note("Pictures for the look: photos, drawings, past generations.")
            } else {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Array(doc.project.references.enumerated()), id: \.element.id) { i, pic in
                        Object3DPictureTile(url: doc.url(pic.file))
                            .mgContextMenu {
                                MGMenuItem.button("Use as Concept") { model.useAsConcept(pic, in: doc) }
                                MGMenuItem.button("Show in Finder") { Object3DFiles.reveal(doc.url(pic.file)) }
                                MGMenuItem.divider
                                MGMenuItem.button("Remove", destructive: true) { model.removePicture(pic.id, from: doc) }
                            }
                            .mgTestAnchor("object3d-reference:\(i)")
                    }
                }
            }
            Button {
                model.addReferences(Object3DFiles.pickImages(multiple: true), to: doc)
            } label: { Label("Add", systemImage: "plus") }
                .buttonStyle(.mg(.bordered))
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Object3DFiles.handleDrop(providers, model: model, doc: doc, asReferences: true)
        }
    }

    private var concepts: some View {
        section("Concepts") {
            if doc.project.concepts.isEmpty {
                note("The picture that gets modelled. Drop one here, or use a reference.")
            } else {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Array(doc.project.concepts.enumerated()), id: \.element.id) { i, pic in
                        let chosen = doc.project.chosenConcept == pic.id
                        Object3DPictureTile(url: doc.url(pic.file), chosen: chosen)
                            .onTapGesture { model.chooseConcept(pic.id, in: doc) }
                            .mgContextMenu {
                                MGMenuItem.button("Choose", checked: chosen) { model.chooseConcept(pic.id, in: doc) }
                                MGMenuItem.button("Show in Finder") { Object3DFiles.reveal(doc.url(pic.file)) }
                                MGMenuItem.divider
                                MGMenuItem.button("Remove", destructive: true) { model.removePicture(pic.id, from: doc) }
                            }
                            .mgTestAnchor("object3d-concept:\(i)")
                    }
                }
            }
            HStack(spacing: 6) {
                Button {
                    for u in Object3DFiles.pickImages(multiple: true) { model.addConcept(u, to: doc) }
                } label: { Label("Add", systemImage: "plus") }
                    .buttonStyle(.mg(.bordered))
                Object3DMakeButton(doc: doc, retexture: false, anchor: "object3d-make")
                if current != nil {
                    Object3DMakeButton(doc: doc, retexture: true, anchor: "object3d-retexture")
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Object3DFiles.handleDrop(providers, model: model, doc: doc)
        }
    }

    private var versions: some View {
        section("Versions") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(doc.project.versions) { v in versionTile(v) }
                }
                .padding(.vertical, 2)
            }
            note("Newer versions stay when you continue from an older one.")
        }
    }

    private func versionTile(_ v: Object3DVersion) -> some View {
        let isCurrent = v.number == current?.number
        let icon: String
        switch v.origin {
        case .generated: icon = "cube"
        case .retextured: icon = "paintbrush"
        case .adjusted: icon = "slider.horizontal.3"
        case .imported: icon = "square.and.arrow.down"
        }
        return VStack(spacing: 3) {
            Model3DThumb(url: doc.glbURL(v))
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous)
                        .stroke(isCurrent ? MG.accent : MG.border, lineWidth: isCurrent ? 2 : 0.5)
                }
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 9))
                Text("v\(v.number)").font(.mgFootnote)
            }
            .foregroundStyle(isCurrent ? MG.accent : MG.secondaryLabel)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.showVersion(v.number, in: doc) }
        .mgHelp(v.note)
        .mgContextMenu {
            MGMenuItem.button("Show") { model.showVersion(v.number, in: doc) }
            MGMenuItem.button("Compare with Shown", enabled: !isCurrent) { doc.compareWith = v.number }
            MGMenuItem.button("Export GLB…") { Object3DFiles.exportGLB(model, doc, version: v.number) }
            MGMenuItem.button("Show in Finder") { Object3DFiles.reveal(doc.glbURL(v)) }
        }
        .mgTestAnchor("object3d-version:\(v.number)")
    }

    private func properties(_ v: Object3DVersion) -> some View {
        section("Properties") {
            VStack(alignment: .leading, spacing: 4) {
                if let q = v.quads { prop("Quads", q.formatted()) } else { prop("Faces", v.faces.map { $0.formatted() } ?? "—") }
                prop("Vertices", v.vertices.map { $0.formatted() } ?? "—")
                prop("Size", Object3DFormat.sizeCM(v) ?? "—")
                prop("Texture", v.textured.map { $0 ? "Yes" : "No" } ?? "—")
                prop("Made", v.note + (v.parent.map { " · from v\($0)" } ?? ""))
                prop("Cost", v.costUSD.map { CostEstimate.format($0) } ?? "—")
            }
        }
    }

    private func prop(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
            Text(value).font(.mgCallout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func pins(_ v: Object3DVersion) -> some View {
        section("Pins") {
            if v.pins.isEmpty {
                note("Turn on Pin, then click a spot on the model to note what needs fixing.")
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(v.pins.enumerated()), id: \.element.id) { i, pin in
                        Object3DPinRow(doc: doc, pin: pin, editingPin: $editingPin)
                            .mgTestAnchor("object3d-pin:\(i)")
                    }
                    if let busy = model.host.agentIsBusy(doc), v.pins.contains(where: { !$0.resolved }) {
                        Button("Ask the Agent to Fix These") {
                            model.host.askAgent(doc, "Fix the open pins on v\(v.number).")
                        }
                        .buttonStyle(.mg(.bordered))
                        .disabled(busy)
                        .mgTestAnchor("object3d-ask-fix-pins")
                    }
                }
            }
        }
    }
}

/// One pin: a coloured dot, its note, a resolved checkbox and delete.
private struct Object3DPinRow: View {
    @Environment(Objects3DModel.self) private var model
    let doc: Object3DDocument
    let pin: Object3DPin
    @Binding var editingPin: UUID?
    @State private var draft: String
    @FocusState private var focused: Bool

    init(doc: Object3DDocument, pin: Object3DPin, editingPin: Binding<UUID?>) {
        self.doc = doc
        self.pin = pin
        _editingPin = editingPin
        _draft = State(initialValue: pin.note)
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(pin.resolved ? MG.success : MG.warning).frame(width: 9, height: 9)
            TextField("What needs fixing here?", text: $draft)
                .textFieldStyle(MGTextFieldStyle())
                .focused($focused)
                .onSubmit { commit() }
            Toggle("", isOn: Binding(get: { pin.resolved },
                                     set: { model.updatePin(pin.id, note: nil, resolved: $0, in: doc) }))
                .toggleStyle(MGCheckboxStyle()).labelsHidden()
                .mgHelp("Resolved")
            Button { model.removePin(pin.id, from: doc) } label: { Image(systemName: "trash") }
                .buttonStyle(.mg(.icon)).mgHelp("Delete the pin")
        }
        .onAppear { if editingPin == pin.id { focusSoon() } }
        .onChange(of: editingPin) { _, id in if id == pin.id { focusSoon() } }
        .onChange(of: focused) { _, now in
            if !now { commit(); if editingPin == pin.id { editingPin = nil } }
        }
        .onChange(of: pin.note) { _, n in if !focused { draft = n } }
    }

    /// Focuses the note once the click that placed the pin is over: set during it, the 3D view the click went to
    /// kept the keyboard and the focus ended up in the chat's composer.
    private func focusSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            if editingPin == pin.id { focused = true }
        }
    }

    private func commit() {
        guard draft != pin.note else { return }
        model.updatePin(pin.id, note: draft, resolved: nil, in: doc)
    }
}

/// A square picture thumbnail, with the accent ring and a check when chosen.
package struct Object3DPictureTile: View {
    package let url: URL
    package var chosen = false
    @State private var image: CGImage?

    package var body: some View {
        let shape = RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous)
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    MG.fill
                }
            }
            .clipShape(shape)
            .overlay { shape.stroke(chosen ? MG.accent : MG.border, lineWidth: chosen ? 2 : 0.5) }
            .overlay(alignment: .topTrailing) {
                if chosen {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(MG.accentForeground, MG.accent)
                        .padding(3)
                }
            }
            .contentShape(shape)
            .task(id: url) {
                let u = url
                image = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 256,
                    ] as CFDictionary)
                }.value
            }
    }
}

/// "Make 3D…" / "Redo Texture…": a button with the Hunyuan3D settings in a popover.
package struct Object3DMakeButton: View {
    @Environment(Objects3DModel.self) private var model
    package let doc: Object3DDocument
    package let retexture: Bool
    package let anchor: String
    package var prominent = false
    @State private var show = false

    private var hasPicture: Bool { doc.project.concept != nil || !doc.project.references.isEmpty }

    package var body: some View {
        Button(retexture ? "Redo Texture…" : "Make 3D…") { show.toggle() }
            .buttonStyle(.mg(prominent ? .prominent : .bordered))
            .disabled(doc.isBusy || !hasPicture)
            .mgHelp(retexture ? "Paint the shown model again from the picture" : "Model the chosen concept (or the first reference)")
            .mgPopover(isPresented: $show, size: CGSize(width: 260, height: retexture ? 180 : 250)) {
                Object3DMakeForm(doc: doc, retexture: retexture) { show = false }.environment(model)
            }
            .mgTestAnchor(anchor)
    }
}

private struct Object3DMakeForm: View {
    @Environment(Objects3DModel.self) private var model
    let doc: Object3DDocument
    let retexture: Bool
    let done: () -> Void
    @State private var settings = Object3DMakeSettings()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(retexture ? "Redo the texture" : "Make 3D").font(.mgHeadline)
            if !retexture {
                HStack(spacing: 8) {
                    Text("Faces").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 60, alignment: .leading)
                    TextField("", value: $settings.faces, format: .number.grouping(.never))
                        .textFieldStyle(MGTextFieldStyle()).frame(width: 90)
                }
                Toggle("Texture", isOn: $settings.texture).toggleStyle(MGCheckboxStyle())
            }
            HStack(spacing: 8) {
                Text("Texture").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 60, alignment: .leading)
                MGMenuButton(kind: .bordered) {
                    MGMenuItem.button("2K", checked: settings.textureSize == "2048") { settings.textureSize = "2048" }
                    MGMenuItem.button("4K", checked: settings.textureSize == "4096") { settings.textureSize = "4096" }
                } label: { Text(settings.textureSize == "4096" ? "4K" : "2K").frame(width: 50, alignment: .leading) }
            }
            let sideCount = doc.project.sideViews.count
            VStack(alignment: .leading, spacing: 3) {
                Toggle("Multi-view", isOn: Binding(get: { doc.project.multiView },
                                                   set: { model.setMultiView($0, in: doc) }))
                    .toggleStyle(MGCheckboxStyle())
                    .disabled(sideCount == 0)
                    .mgTestAnchor("object3d-make-multiview")
                Text(sideCount > 0 ? "Sends \(sideCount) side view\(sideCount == 1 ? "" : "s") to Hunyuan3D-2mv"
                                   : "Add side views in Views to use this")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(retexture ? "Redo" : "Make") {
                    if retexture { model.retexture(doc, settings: settings) } else { model.makeModel(doc, settings: settings) }
                    done()
                }
                .buttonStyle(.mg(.prominent))
                .disabled(doc.isBusy)
            }
        }
        .padding(16)
    }
}
