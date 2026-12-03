import Foundation
import GraphRuntime
import MLX
import MLXDiffusionCore
@testable import NodesRemote
import NodesStandard
import Testing

@Suite(.serialized)
struct UpscaleNodesTests {
    static let hasServer = GPUServerFixture.python != nil
    var server: GPUServerFixture { GPUServerFixture.shared! }
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("upscale-out-\(UUID().uuidString)")

    func spec(_ schema: NodeSchema, _ name: String) -> InputSpec? { schema.inputs.first { $0.name == name } }

    func run(_ nodes: [GraphNode]) async throws -> RunResult {
        server.install()
        let executor = GraphExecutor(registry: RemoteNodes.makeRegistry())
        return try await executor.run(Graph(nodes: nodes), targets: [nodes.last!.id]) { _ in }
    }

    // MARK: size rule

    @Test func targetSizeFollowsTheServersRule() {
        func size(_ w: Int, _ h: Int, _ t: String, _ max: Int) -> [Int]? {
            Upscale.targetSize(width: w, height: h, target: t, maxLong: max).map { [$0.width, $0.height] }
        }
        #expect(size(1344, 768, "4k", Upscale.videoMaxLong) == [3840, 2194])
        #expect(size(1024, 1024, "4k", Upscale.imageMaxLong) == [3840, 3840])
        #expect(size(1024, 1024, "4x", Upscale.imageMaxLong) == [4096, 4096])
        #expect(size(832, 480, "4x", Upscale.videoMaxLong) == [3328, 1920])
        #expect(size(4000, 3000, "4k", Upscale.imageMaxLong) == nil)
        #expect(size(512, 288, "4k", Upscale.imageMaxLong) == [3840, 2160])
        #expect(size(512, 288, "2x", Upscale.imageMaxLong) == [1024, 576])
    }

    // MARK: schemas

    @Test func nodesAreRegisteredWithTheirTasks() {
        for (type, task) in [("RemoteUpscaleImage", "upscale-image"), ("RemoteUpscaleVideo", "upscale-video")] {
            #expect(RemoteNodes.taskID(forNodeType: type) == task)
            #expect(RemoteNodes.types.contains(type))
        }
        let image = RemoteUpscaleImageNode.schema, video = RemoteUpscaleVideoNode.schema
        #expect(image.type == "RemoteUpscaleImage" && image.category == "remote")
        #expect(image.displayName == "SeedVR2 Upscale Picture (Cloud GPU)")
        #expect(video.displayName == "SeedVR2 Upscale Video (Cloud GPU)")
        #expect(image.outputs.map(\.name) == ["image"] && video.outputs.map(\.name) == ["video"])
        #expect(spec(image, "image")?.type == .image && spec(video, "video")?.type == .video)
        for schema in [image, video] {
            #expect(spec(schema, "fast")?.type == .bool)
            if case .bool(let b)? = spec(schema, "fast")?.defaultValue { #expect(b) } else { Issue.record("fast default") }
            if case .string(let t)? = spec(schema, "target")?.defaultValue { #expect(t == "4k") } else { Issue.record("target") }
            if case .string(let c)? = spec(schema, "color")?.defaultValue { #expect(c == "lab") } else { Issue.record("color") }
            if case .int(let s)? = spec(schema, "seed")?.defaultValue { #expect(s == 42) } else { Issue.record("seed") }
            #expect(spec(schema, "batch") == nil)
            #expect(spec(schema, "server") != nil)
        }
    }

    // MARK: against the server fixture

    @Test(.enabled(if: hasServer)) func imageUpscalesToTheSizeTheRuleSays() async throws {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let png = out.appendingPathComponent("small.png")
        try ImageArray.savePNG(MLXArray.ones([288, 512, 4]) * MLXArray([Float(0.8), 0.4, 0.2, 1]), to: png)
        let result = try await run([
            GraphNode(id: "p", type: "LoadImage", inputs: ["path": .value(.string(png.path))]),
            GraphNode(id: "up", type: "RemoteUpscaleImage", inputs: ["image": .link(node: "p", output: "image")]),
            GraphNode(id: "show", type: "PreviewImage", inputs: ["image": .link(node: "up", output: "image")]),
        ])
        guard case .object(let o)? = result.outputs["show"]?["image"], let image = o as? MLXArray else {
            Issue.record("no image")
            return
        }
        #expect(image.shape[0] == 2160 && image.shape[1] == 3840)
    }

    @Test(.enabled(if: hasServer)) func videoUpscalesToTheSizeTheRuleSays() async throws {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let mp4 = out.appendingPathComponent("small.mp4")
        try await MediaIO.writeVideo(MediaOps.testPattern(width: 320, height: 180, frames: 24, fps: 12), to: mp4)
        let result = try await run([
            GraphNode(id: "v", type: "LoadVideo", inputs: ["path": .value(.string(mp4.path))]),
            GraphNode(id: "up", type: "RemoteUpscaleVideo", inputs: ["video": .link(node: "v", output: "video")]),
            GraphNode(id: "show", type: "SaveVideo", inputs: [
                "video": .link(node: "up", output: "video"), "directory": .value(.string(out.path))]),
        ])
        guard case .object(let o)? = result.outputs["show"]?["video"], let clip = o as? VideoClip else {
            Issue.record("no video")
            return
        }
        #expect(clip.frames.shape[1] == 2160 && clip.frames.shape[2] == 3840)
        #expect(clip.frames.shape[0] == 24)
    }
}
