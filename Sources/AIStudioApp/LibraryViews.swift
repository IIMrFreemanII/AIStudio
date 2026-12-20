import AppKit
import GraphRuntime
import MGDesign
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import SwiftUI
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

struct LibraryThumb: View {
    let url: URL?
    let kind: LoRARemote.Kind
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.fill)
            if let url, let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: kind == .lora ? "slider.horizontal.3" : "cube").foregroundStyle(MG.tertiaryLabel)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
    }
}

struct FamilyBadge: View {
    let family: String?
    var body: some View {
        Text(LoRASources.familyName(family))
            .font(.mg(size: 10, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(MG.fill))
            .foregroundStyle(MG.secondaryLabel)
    }
}

/// "Mac ✓", "GPU ↓ 41 % …", "Mac —": where an item is installed.
struct StateChip: View {
    let title: String
    let state: LinkLibrary.State

    var body: some View {
        HStack(spacing: 4) {
            switch state {
            case .installed: Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.success)
            case .working: MGSpinner().controlSize(.mini)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MG.warning)
            case .checking: MGSpinner().controlSize(.mini)
            case .absent, .unknown: Image(systemName: "minus.circle").foregroundStyle(MG.tertiaryLabel)
            }
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .font(.mg(size: 10).monospacedDigit())
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(MG.fill))
        .foregroundStyle(MG.secondaryLabel)
        .mgHelp(help)
    }

    var text: String {
        switch state {
        case .working(let line): return "\(title) · \(line)"
        case .failed: return "\(title) · failed"
        default: return title
        }
    }

    var help: String {
        switch state {
        case .installed: return "Installed on \(title)"
        case .absent: return "Not on \(title)"
        case .unknown: return "\(title): not checked"
        case .checking: return "Checking \(title)…"
        case .working(let line): return line
        case .failed(let why): return why
        }
    }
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

