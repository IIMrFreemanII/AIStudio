import AppKit
import GraphRuntime
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import UniformTypeIdentifiers

/// What the Add sheet adds: a link, or a file from disk. `node`: a LoRA node to point at the new item.
struct LibraryAddRequest: Identifiable {
    enum Source { case link, file(URL) }
    let id = UUID()
    var source: Source
    var node: String?
    /// The node input the new item goes into (`lora`, or `model` for a cloud model node).
    var input = "lora"
}

@MainActor
func chooseLoRAFile() -> URL? {
    let p = NSOpenPanel()
    p.allowedContentTypes = [UTType(filenameExtension: "safetensors") ?? .data]
    p.message = "Choose a LoRA (.safetensors) to add to the library."
    return p.runModal() == .OK ? p.url : nil
}

@MainActor func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: - the LoRA nodes: picker and inspector card

extension AppModel {
    /// The family a LoRA node's LoRAs must fit: the cloud image node's for a cloud LoRA, else the graph's model
    /// folder's.
    package func loraFamily(for node: GraphNode) -> String? {
        if node.type == "RemoteLoRA" { return cloudImageNode.flatMap { RemoteNodes.libraryFamilies[$0.type] } ?? "flux.1" }
        guard let path = firstNode(ofType: "LoadModel").flatMap({ n -> String? in
            if case .value(.string(let p))? = n.inputs["path"] { return p }
            return nil
        }), !path.isEmpty else { return nil }
        let cls = ModelRegistry.className(at: ModelPaths.resolve(path)) ?? ""
        if cls.contains("Flux") { return "flux.1" }
        if cls.contains("Wan") { return "wan-2.2-t2v" }
        if cls.contains("Qwen") { return "qwen-image-2.1" }
        return nil
    }
}

