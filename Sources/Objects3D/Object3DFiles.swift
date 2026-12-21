import AIStudioLibrary
import AppKit
import Foundation
import MLXDiffusionCore
import UniformTypeIdentifiers

/// The 3D object's file panels (open, save) and Finder, for the workspace's buttons: they stay in the model's side, as
/// the plan says (docs/metalgraphics-migration-plan.md, phase 5.8).
@MainActor
package enum Object3DFiles {
    package static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension.lowercased())?.conforms(to: .image) ?? false
    }

    package static func isGLB(_ url: URL) -> Bool { url.pathExtension.lowercased() == "glb" }

    package static func pickImages(multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.urls : []
    }

    package static func pickGLB() -> URL? {
        let panel = NSOpenPanel()
        if let t = UTType(filenameExtension: "glb") { panel.allowedContentTypes = [t] }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    package static func exportGLB(_ model: Objects3DModel, _ doc: Object3DDocument, version: Int) {
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: "glb") { panel.allowedContentTypes = [t] }
        panel.nameFieldStringValue = "\(doc.project.name) v\(version).glb"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do { try model.exportGLB(doc, version: version, to: dest) }
        catch { doc.error = "Couldn't export: \(error.localizedDescription)" }
    }

    /// Writes the version as an OBJ (with its MTL and textures) where the user picks; a remeshed version keeps real quads.
    package static func exportOBJ(_ model: Objects3DModel, _ doc: Object3DDocument, version: Int) {
        guard let v = doc.project.versions.first(where: { $0.number == version }) else { return }
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: "obj") { panel.allowedContentTypes = [t] }
        panel.nameFieldStringValue = "\(doc.project.name) v\(version).obj"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do { _ = try Model3DOBJ.write(glb: doc.glbURL(v), to: dest) }
        catch { doc.error = "Couldn't export: \(error.localizedDescription)" }
    }

    package static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

/// Number formats for versions.
package enum Object3DFormat {
    /// "32 × 120 × 28 cm" (width × height × depth), nil without a size.
    package static func sizeCM(_ v: Object3DVersion) -> String? {
        guard let s = v.size, s.count == 3 else { return nil }
        func n(_ m: Double) -> String {
            let cm = (m * 100 * 10).rounded() / 10
            return cm == cm.rounded() ? String(Int(cm)) : String(format: "%.1f", cm)
        }
        return "\(n(s[0])) × \(n(s[1])) × \(n(s[2])) cm"
    }
}
