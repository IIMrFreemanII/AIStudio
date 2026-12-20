import AppKit
import GraphRuntime
import AIStudioLibrary
import MGDesign
import SwiftUI
import NodesRemote

/// The mask editor for one Load Image node; the painted mask is wired in as inpainting.
struct MaskEditorSheet: View {
    @Environment(AppModel.self) private var model
    let target: MaskEditorTarget

    var body: some View {
        MaskEditorView(imageURL: URL(fileURLWithPath: target.imagePath),
                       existingMask: model.maskPath.map { URL(fileURLWithPath: $0) },
                       saveDirectory: model.maskDirectory) { url in
            model.setMask(url, undoManager: model.activeUndoManager)
            model.groupAddedChain(.inpaint)
            model.reloadAssets()
        }
    }
}
