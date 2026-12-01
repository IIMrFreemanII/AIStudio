import Foundation
import GraphRuntime
import MLX
import MLXDiffusionCore
@testable import NodesRemote
import NodesStandard
import Testing

@Suite(.serialized)
struct Model3DNodesTests {
    static let hasServer = GPUServerFixture.python != nil
    var server: GPUServerFixture { GPUServerFixture.shared! }
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("model3d-out-\(UUID().uuidString)")

    func run(_ nodes: [GraphNode]) async throws -> RunResult {
        if Self.hasServer { server.install() }
        let executor = GraphExecutor(registry: RemoteNodes.makeRegistry())
        return try await executor.run(Graph(nodes: nodes), targets: [nodes.last!.id]) { _ in }
    }

    func picture() throws -> URL {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let png = out.appendingPathComponent("ref.png")
        try ImageArray.savePNG(MLXArray.ones([64, 64, 4]) * MLXArray([Float(0.8), 0.4, 0.2, 1]), to: png)
        return png
    }

    /// A minimal valid GLB (JSON chunk only) of about `size` bytes.
    func writeGLB(_ name: String, padding: Int = 0) throws -> URL {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var json = Data(#"{"asset":{"version":"2.0"}}"#.utf8)
        json.append(Data(repeating: 0x20, count: padding))
        while json.count % 4 != 0 { json.append(0x20) }
        func le(_ v: Int) -> Data { Data((0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        var data = Data()
        data.append(le(0x46546C67)); data.append(le(2)); data.append(le(20 + json.count))
        data.append(le(json.count)); data.append(le(0x4E4F534A)); data.append(json)
        let url = out.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func model(_ result: RunResult, _ node: String, _ key: String) -> Model3D? {
        if case .object(let o)? = result.outputs[node]?[key] { return o as? Model3D }
        return nil
    }

    @Test(.enabled(if: hasServer)) func pictureToModelSavesGLBAndUSDZWithGraphAndInfo() async throws {
        let png = try picture()
        let result = try await run([
            GraphNode(id: "p", type: "LoadImage", inputs: ["path": .value(.string(png.path))]),
            GraphNode(id: "h", type: "RemoteHunyuan3D", inputs: ["image": .link(node: "p", output: "image"),
                                                                 "steps": .value(.int(2))]),
            GraphNode(id: "save", type: "SaveModel3D", inputs: [
                "model": .link(node: "h", output: "model"), "directory": .value(.string(out.path))]),
        ])
        let glb = out.appendingPathComponent("model_00001.glb")
        let usdz = out.appendingPathComponent("model_00001.usdz")
        #expect(FileManager.default.fileExists(atPath: glb.path))
        #expect(FileManager.default.fileExists(atPath: usdz.path))
        let extras = GLBFile.extras(of: glb)
        #expect(extras[GLBFile.graphKey]?.contains("RemoteHunyuan3D") == true)
        let info = try JSONDecoder().decode(Model3DInfo.self, from: Data((extras[GLBFile.infoKey] ?? "").utf8))
        #expect(info.faces == 12 && info.textured == true)
        let saved = try #require(model(result, "save", "model3d"))
        #expect(saved.usdz == usdz && saved.glb == glb)
    }

    @Test(.enabled(if: hasServer)) func meshOpsMovesPivotAndKeepsUSDZ() async throws {
        let png = try picture()
        let result = try await run([
            GraphNode(id: "p", type: "LoadImage", inputs: ["path": .value(.string(png.path))]),
            GraphNode(id: "h", type: "RemoteHunyuan3D", inputs: ["image": .link(node: "p", output: "image"),
                                                                 "steps": .value(.int(2))]),
            GraphNode(id: "ops", type: "RemoteMeshOps", inputs: [
                "model": .link(node: "h", output: "model"), "pivot": .value(.string("bottom")),
                "size": .value(.double(2)), "size_axis": .value(.string("height"))]),
            GraphNode(id: "save", type: "SaveModel3D", inputs: [
                "model": .link(node: "ops", output: "model"), "directory": .value(.string(out.path))]),
        ])
        let glb = out.appendingPathComponent("model_00001.glb")
        let usdz = out.appendingPathComponent("model_00001.usdz")
        #expect(FileManager.default.fileExists(atPath: glb.path))
        #expect(FileManager.default.fileExists(atPath: usdz.path))
        let saved = try #require(model(result, "save", "model3d"))
        let height = try #require(saved.info.size?[1])
        #expect(abs(height - 2.0) < 0.001)
    }

    @Test(.enabled(if: hasServer)) func aLoadedMeshIsUploadedAndSizesTheModel() async throws {
        let png = try picture()
        let glb = try writeGLB("mesh.glb", padding: 3000)
        let bytes = try Data(contentsOf: glb).count
        let result = try await run([
            GraphNode(id: "p", type: "LoadImage", inputs: ["path": .value(.string(png.path))]),
            GraphNode(id: "m", type: "LoadModel3D", inputs: ["path": .value(.string(glb.path))]),
            GraphNode(id: "h", type: "RemoteHunyuan3D", inputs: [
                "image": .link(node: "p", output: "image"), "mesh": .link(node: "m", output: "model"),
                "steps": .value(.int(2))]),
            GraphNode(id: "save", type: "SaveModel3D", inputs: [
                "model": .link(node: "h", output: "model"), "directory": .value(.string(out.path))]),
        ])
        let made = try #require(model(result, "save", "model3d"))
        let s = max(0.5, Double(bytes) / 1000)
        #expect(made.info.size == [s, s, s])
    }

    @Test(.enabled(if: hasServer)) func aMeshWithoutTextureIsRefused() async throws {
        let png = try picture()
        let glb = try writeGLB("mesh2.glb")
        do {
            _ = try await run([
                GraphNode(id: "p", type: "LoadImage", inputs: ["path": .value(.string(png.path))]),
                GraphNode(id: "m", type: "LoadModel3D", inputs: ["path": .value(.string(glb.path))]),
                GraphNode(id: "h", type: "RemoteHunyuan3D", inputs: [
                    "image": .link(node: "p", output: "image"), "mesh": .link(node: "m", output: "model"),
                    "texture": .value(.bool(false)), "steps": .value(.int(2))]),
            ])
            Issue.record("should have thrown")
        } catch {
            #expect(String(describing: error).contains("only its texture is made"))
        }
    }

    @Test func loadingANonGLBThrows() async throws {
        let png = try picture()
        await #expect(throws: (any Error).self) {
            _ = try await run([GraphNode(id: "m", type: "LoadModel3D", inputs: ["path": .value(.string(png.path))])])
        }
    }

    @Test func previewReturnsTheGLBAndFlag() async throws {
        let glb = try writeGLB("p.glb")
        let result = try await run([
            GraphNode(id: "m", type: "LoadModel3D", inputs: ["path": .value(.string(glb.path))]),
            GraphNode(id: "show", type: "PreviewModel3D", inputs: ["model": .link(node: "m", output: "model")]),
        ])
        guard case .object(let o)? = result.outputs["show"]?["model3d_url"], let url = o as? URL else {
            Issue.record("no url")
            return
        }
        #expect(url == glb)
        if case .bool(let b)? = result.outputs["show"]?["preview"] { #expect(b) } else { Issue.record("no preview flag") }
    }
}
