import AIStudioLibrary
import AppKit
import AVFoundation
import ImageIO
import MGDesign
import QuickLookThumbnailing
import Render3D
import SwiftUI
import UniformTypeIdentifiers

/// The "Inspect" menu: material views (base colour, roughness, metallic, AO, UV checker).
package struct Model3DInspectMenu: View {
    @Binding package var mode: Model3DViewMode
    package init(mode: Binding<Model3DViewMode>) { _mode = mode }

    package var body: some View {
        let current = mode
        let binding = $mode
        MGMenuButton("Inspect") {
            for m in Model3DViewMode.inspect {
                MGMenuItem.button(m.title, checked: current == m) { binding.wrappedValue = m }
            }
        }
        .mgHelp("Material views: base colour, roughness, metallic, AO and a UV checker")
    }
}


// MARK: thumbnail

/// A thumbnail: the poster, aspect-fit; while rendering (or when there's no model file) a cube placeholder.
package struct Model3DThumb: View {
    package let url: URL
    package init(url: URL) { self.url = url }
    @State private var poster: CGImage?

    package var body: some View {
        Rectangle().fill(MG.fill)
            .overlay {
                if let poster {
                    Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit).padding(4)
                } else {
                    Image(systemName: "cube").font(.system(size: 22, weight: .light)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            .task(id: url) {
                poster = Model3DPoster.cached(url)
                if poster == nil { poster = await Model3DPoster.image(for: url) }
            }
    }
}

// MARK: viewer

package struct Model3DView: View {
    let url: URL
    var controls: Bool = true

    package init(url: URL, controls: Bool = true) { self.url = url; self.controls = controls }

    @Environment(MGPresenter.self) private var presenter: MGPresenter?
    @State private var live: LiveModel3D?
    @State private var loading = true
    @State private var mode: Model3DViewMode = .textured
    /// What the bar's status shows while a render job runs ("Turntable 40%", "Rendering still…").
    @State private var job: String?
    @State private var handle = Model3DViewHandle()
    @State private var lighting = Model3DLighting()
    /// Ray-tracing refinement of the live view while it runs (done, target); nil when finished.
    @State private var refine: (done: Int, target: Int)?

    private var usdz: URL? { Model3DPoster.usdz(for: url) }
    private var glb: URL? { Model3DOffscreen.glb(for: url) }

    private var wantsLive: Bool { glb != nil && RenderDevice.shared != nil }

    package var body: some View {
        if usdz != nil || glb != nil {
            VStack(spacing: 0) {
                ZStack {
                    if let live {
                        Model3DLiveView(model: live, mode: mode, handle: handle, lighting: lighting) { done, target in
                            let next: (done: Int, target: Int)? = done < target ? (done, target) : nil
                            if refine?.done != next?.done || refine?.target != next?.target { refine = next }
                        }
                    } else if glb != nil && RenderDevice.shared == nil {
                        MGEmptyState(symbol: "exclamationmark.triangle", title: "3D needs Apple silicon",
                                     message: Model3DOffscreen.unsupported)
                    } else if glb == nil {
                        MGEmptyState(symbol: "cube", title: "No GLB for this model",
                                     message: "Open the USDZ to see it in Quick Look.")
                    }
                    if loading && wantsLive { ProgressView().controlSize(.small) }
                    if !loading && live == nil && wantsLive {
                        MGEmptyState(symbol: "exclamationmark.triangle", title: "Couldn't load the model",
                                     message: "\((glb ?? usdz)?.lastPathComponent ?? url.lastPathComponent) can't be read.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if controls { bar }
            }
            .task(id: url) {
                loading = true
                live = nil
                if wantsLive, let glb { live = await Model3DLiveCache.load(glb) }
                loading = false
            }
        } else {
            VStack(spacing: 0) {
                MGEmptyState(symbol: "cube", title: "No model to show",
                             message: "This model has no GLB or USDZ beside it.")
                if controls {
                    HStack { Spacer(); revealButton }.padding(8)
                }
            }
        }
    }

    private var revealButton: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
            .buttonStyle(.mg(.bordered)).controlSize(.small).mgHelp("Show in Finder")
    }

    private var bar: some View {
        HStack(spacing: 10) {
            MGSegmentedPicker(selection: $mode, options: Model3DViewMode.main.map { ($0, $0.title) })
                .frame(width: 280)
            Model3DInspectMenu(mode: $mode)
            if let job {
                Text(job).font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            } else if let refine {
                Text("Ray tracing \(refine.done)/\(refine.target)")
                    .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            } else if let live {
                Text("\(live.faces.formatted()) faces · \(live.vertices.formatted()) vertices")
                    .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 8)
            Group {
                Model3DLightingMenu(lighting: $lighting)
                MGMenuButton("Render") {
                    MGMenuItem.button("Still · PNG 2048 px…") { exportStill(2048, .png) }
                    MGMenuItem.button("Still · PNG 4096 px…") { exportStill(4096, .png) }
                    MGMenuItem.button("Still · EXR 2048 px (HDR)…") { exportStill(2048, .exr) }
                    MGMenuItem.divider
                    MGMenuItem.button("Turntable · 1024 px…") { exportTurntable(1024) }
                    MGMenuItem.button("Turntable · 2160 px…") { exportTurntable(2160) }
                }
                .disabled(job != nil || live == nil)
                .mgHelp("Save a picture of the model as it is shown, or a 4 second MP4 of it turning around")
                if let glb {
                    Button("Export GLB…") { save(glb, type: UTType(filenameExtension: "glb")) }
                }
                if let usdz {
                    Button("Export USDZ…") { save(usdz, type: .usdz) }
                    Button("Open USDZ") { NSWorkspace.shared.open(usdz) }
                        .mgHelp("Open in Preview / Quick Look")
                }
                revealButton
            }
            .buttonStyle(.mg(.bordered)).controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(MG.barOverContent)
        .overlay(alignment: .top) { Rectangle().fill(MG.separator).frame(height: 1) }
    }

    // MARK: actions

    private func fail(_ title: String, _ error: Error) {
        if let presenter {
            presenter.alert(title, message: "\(error.localizedDescription)", actions: [MGAlertAction(label: "OK")])
        } else {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "\(error.localizedDescription)"
            alert.runModal()
        }
    }

    private func save(_ source: URL, type: UTType?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        if let type { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            fail("Couldn't save \(dest.lastPathComponent)", error)
        }
    }

    /// A still of the model from the viewer's camera, its long side `px`.
    private func exportStill(_ px: Int, _ format: Model3DStill.Format) {
        guard let glb, let camera = handle.camera else { return }
        let (width, height) = Model3DStill.size(long: px, aspect: handle.aspect)
        let panel = NSSavePanel()
        let ext = format == .png ? "png" : "exr"
        if let type = format == .png ? UTType.png : UTType(filenameExtension: "exr") { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-still." + ext
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        job = "Rendering still…"
        let mode = mode, lighting = lighting
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Model3DStill.export(glb: glb, camera: camera, width: width, height: height, mode: mode,
                                            lighting: lighting, format: format, to: dest)
                }.value
                job = nil
            } catch {
                job = nil
                fail("Couldn't render the still", error)
            }
        }
    }

    private func exportTurntable(_ size: Int) {
        guard let glb else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-turntable.mp4"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        job = "Turntable 0%"
        let mode = mode, lighting = lighting
        Task {
            do {
                try await Model3DTurntable.export(glb: glb, to: dest, size: size, mode: mode, lighting: lighting) { fraction in
                    Task { @MainActor in job = "Turntable \(Int(fraction * 100))%" }
                }
                job = nil
            } catch {
                job = nil
                fail("Couldn't make the turntable", error)
            }
        }
    }
}

