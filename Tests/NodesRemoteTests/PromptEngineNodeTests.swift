import CoreGraphics
import Foundation
import GraphRuntime
import ImageIO
@testable import NodesRemote
import Testing
import UniformTypeIdentifiers

/// The Prompt Engine node with a stub engine: the hook gets the node's inputs, the outputs feed the graph, and the
/// same inputs reuse the result. Serialized: the hook is global.
@Suite(.serialized)
struct PromptEngineNodeTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [PromptEngineHooks.Request] = []
        var requests: [PromptEngineHooks.Request] { lock.withLock { _requests } }
        func add(_ r: PromptEngineHooks.Request) { lock.withLock { _requests.append(r) } }
    }

    static func png() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("engine-node-\(UUID().uuidString).png")
        let ctx = CGContext(data: nil, width: 8, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 12))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    static func graph(idea: String) -> Graph {
        Graph(nodes: [
            GraphNode(id: "e", type: "PromptEngine", inputs: [
                "idea": .value(.string(idea)), "target": .value(.string("chroma")), "character": .value(.string(" Mia ")),
                "aspect": .value(.string("landscape")),
            ]),
            GraphNode(id: "p", type: "PreviewImage", inputs: ["image": .link(node: "e", output: "image")]),
        ])
    }

    @Test func runsTheEngineOnceForTheSameInputs() async throws {
        let picture = try Self.png()
        let calls = Calls()
        PromptEngineHooks.install { request, status in
            calls.add(request)
            status("Try 1: looking")
            return .init(prompt: "a fox in snow", negative: "blurry", seed: 42, model: "tune", imageFile: picture.path, passed: true)
        }
        defer { PromptEngineHooks.install(nil) }
        let executor = GraphExecutor(registry: RemoteNodes.makeRegistry())
        final class Log: @unchecked Sendable { var statuses: [String] = [] }
        let log = Log()
        let first = try await executor.run(Self.graph(idea: "a fox in the snow"), targets: ["p"]) { e in
            if case .nodeStatus(_, let t?) = e { log.statuses.append(t) }
        }
        #expect(calls.requests == [.init(idea: "a fox in the snow", target: "chroma", character: "Mia", aspect: "landscape")])
        #expect(first.outputs["p"]?["image"] != nil, "the passing picture reaches the next node")
        #expect(log.statuses.contains("Try 1: looking") && log.statuses.contains("Passed: seed 42"))
        let again = try await executor.run(Self.graph(idea: "a fox in the snow"), targets: ["p"]) { _ in }
        #expect(again.cached.contains("e") && calls.requests.count == 1, "same inputs: no second run")
        _ = try await executor.run(Self.graph(idea: "a fox at night"), targets: ["p"]) { _ in }
        #expect(calls.requests.count == 2, "a new idea runs it again")
    }

    @Test func needsTheAppAndAnIdea() async throws {
        PromptEngineHooks.install(nil)
        let executor = GraphExecutor(registry: RemoteNodes.makeRegistry())
        do {
            _ = try await executor.run(Self.graph(idea: "a fox"), targets: ["p"]) { _ in }
            Issue.record("expected an error")
        } catch {
            #expect(String(describing: error).contains("noEngine"), "no hook: it runs only in the app")
        }
        PromptEngineHooks.install { _, _ in Issue.record("ran with no idea"); throw CancellationError() }
        defer { PromptEngineHooks.install(nil) }
        do {
            _ = try await executor.run(Self.graph(idea: "   "), targets: ["p"]) { _ in }
            Issue.record("expected an error")
        } catch {
            #expect(String(describing: error).contains("emptyIdea") || error.localizedDescription.contains("Type the idea"))
        }
    }

    @Test func outputsFeedACloudImageNode() {
        let outs = PromptEngineNode.schema.outputs.map(\.name)
        #expect(outs == ["prompt", "negative", "loras", "seed", "model", "image"])
        #expect(PromptEngineNode.schema.inputs.first { $0.name == "target" }.map { if case .choice(let c)? = $0.widget { c } else { [] } }
                == PromptEngineNode.targets)
        #expect(RemoteNodes.makeRegistry().schema("PromptEngine") != nil)
    }
}
