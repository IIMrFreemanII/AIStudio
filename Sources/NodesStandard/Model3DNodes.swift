import Foundation
import GraphRuntime
import MLXDiffusionCore

/// Writes a 3D model (a GLB carrying the graph and the model's info, and its USDZ beside it) to a folder.
public struct SaveModel3DNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "SaveModel3D", displayName: "Save 3D Model", category: "3d",
        inputs: [
            InputSpec("model", .model3d),
            InputSpec("filename_prefix", .string, default: .string("model")),
            InputSpec("directory", .string, default: .string("outputs"), widget: .filePath),
        ],
        outputs: [], isOutput: true, alwaysExecute: true)
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let model: Model3D = try inputs.object("model")
        let dir = try StandardNodes.outputDirectory(try inputs.string("directory"))
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = nextMediaFilename(in: dir, prefix: try inputs.string("filename_prefix"), ext: "glb")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let info = String(decoding: try encoder.encode(model.info), as: UTF8.self)
        let extras = mediaMetadata(context).merging([GLBFile.infoKey: info]) { a, _ in a }
        try GLBFile.addingExtras(extras, to: Data(contentsOf: model.glb)).write(to: url, options: .atomic)
        var usdz: URL?
        if let source = model.usdz {
            let target = url.deletingPathExtension().appendingPathExtension("usdz")
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: source, to: target)
            usdz = target
        }
        return ["model3d_url": .object(url),
                "model3d": .object(Model3D(glb: url, usdz: usdz, picture: model.picture, info: model.info))]
    }
}

/// Shows a 3D model in the app without saving it (the file already lives in the preview or input folder).
public struct PreviewModel3DNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "PreviewModel3D", displayName: "Preview 3D Model", category: "3d",
        inputs: [InputSpec("model", .model3d)], outputs: [], isOutput: true, alwaysExecute: true)
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let model: Model3D = try inputs.object("model")
        return ["model3d_url": .object(model.glb), "preview": .bool(true)]
    }
}

/// Reads a .glb file (and the .usdz beside it, when there is one).
public struct LoadModel3DNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "LoadModel3D", displayName: "Load 3D Model", category: "3d",
        inputs: [InputSpec("path", .string, default: .string(""), widget: .filePath)],
        outputs: [OutputSpec("model", .model3d)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let url = try StandardNodes.inputFile(try inputs.string("path"))
        guard url.pathExtension.lowercased() == "glb" else {
            throw GraphError.nodeFailed(node: inputs.nodeID, message: "\(url.lastPathComponent) isn't a .glb file")
        }
        return ["model": .object(try Model3D.load(glb: url))]
    }
}
