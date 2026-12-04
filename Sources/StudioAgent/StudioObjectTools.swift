import AIStudioAppCore
import Agent
import AIStudioLibrary
import Foundation
import LLMClient
import Objects3D
import ChatKit
import Object3DChats

/// The Studio agent's 3D object tools: the object agent's own tools (Object3DTools), named object_…, acting on the
/// 3D object in front, and object_create. One per reply, so what a tool keeps between calls (the pin looked at) lasts the reply.
@MainActor package final class StudioObjectTools {
    let app: AppModel
    let chat: ChatDocument
    /// The object agent's tools built for each open object, keyed by their original names.
    private var built: [UUID: [String: any AgentTool]] = [:]

    package init(app: AppModel, chat: ChatDocument) {
        self.app = app
        self.chat = chat
    }

    static func studioName(_ name: String) -> String { name.hasPrefix("object_") ? name : "object_" + name }

    package func tools(_ s: StudioSession) -> [any AgentTool] {
        // Only for names, descriptions, parameters and previews; never run.
        let template = Object3DDocument(project: Object3DProject(name: "Template"),
                                        folder: FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-object-template", isDirectory: true))
        let proxies: [any AgentTool] = Object3DTools.tools(objects: app.objects3D, doc: template, chat: chat).map { t in
            ObjectProxy(template: t, name: Self.studioName(t.name), owner: self)
        }
        return [create(s)] + proxies
    }

    /// The 3D object in front.
    func front() throws -> Object3DDocument {
        if case .object3d(let id) = app.frontItem, let doc = app.objects.first(where: { $0.id == id }) { return doc }
        throw ToolError("No 3D object is in front: make one with object_create, or bring one forward with studio_open what: object.")
    }

    /// The real tool `name` (an original Object3DTools name) for the object in front.
    fileprivate func real(_ name: String) throws -> any AgentTool {
        let doc = try front()
        if built[doc.id] == nil {
            built[doc.id] = Dictionary(uniqueKeysWithValues: Object3DTools.tools(objects: app.objects3D, doc: doc, chat: chat).map { ($0.name, $0) })
        }
        guard let tool = built[doc.id]?[name] else { throw ToolError("No such 3D object tool: \(name).") }
        return tool
    }

    // MARK: object_create

    private static let pictureTypes: Set<String> = ["png", "jpg", "jpeg", "webp", "heic"]

    private func create(_ s: StudioSession) -> StudioTool {
        StudioTool("object_create", effect: .studio,
                   "Makes a new 3D object (a model for a game or a film prop) and brings it to the front. Optional: a brief, a picture to model from (becomes the chosen concept), reference pictures for the look, or a GLB to import as v1. Files: absolute paths or starting with ~. Then use the object_… tools.",
                   Self.createParameters,
                   title: { a in "Made the 3D object" + (a.string("name").map { " “\($0)”" } ?? "") }) { a, id in
            ToolOutput(try await self.createObject(s, a, id))
        }
    }

    /// object_create's parameters (written out: `references` is an array of strings, which StudioTools.p can't say).
    private static let createParameters: LLMClient.JSONValue = {
        func str(_ d: String) -> LLMClient.JSONValue { .object(["type": .string("string"), "description": .string(d)]) }
        return .object(["type": .string("object"), "required": .array([]), "properties": .object([
            "name": str("The object's name"),
            "brief": str("What it is, for what (game prop, film prop), its style and real size"),
            "picture": str("A picture file to model from (becomes the chosen concept)"),
            "references": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                   "description": .string("Picture files for the look")]),
            "model": str("A .glb file to import as v1"),
        ])])
    }()

    private static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private func createObject(_ s: StudioSession, _ a: ToolArgs, _ id: String) async throws -> String {
        let app = self.app
        var picture: URL?
        var refs: [URL] = []
        var model: URL?
        func check(_ path: String, _ kinds: Set<String>, _ what: String) throws -> URL {
            let url = Self.fileURL(path)
            guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("\(what) file not found: \(path)") }
            guard kinds.contains(url.pathExtension.lowercased()) else {
                throw ToolError("\(path) is not a \(what) file (\(kinds.sorted().joined(separator: ", ")))")
            }
            return url
        }
        if let p = a.string("picture"), !p.isEmpty { picture = try check(p, Self.pictureTypes, "picture") }
        for r in (a.raw["references"] as? [Any]) ?? [] {
            if let p = r as? String, !p.isEmpty { refs.append(try check(p, Self.pictureTypes, "picture")) }
        }
        if let m = a.string("model"), !m.isEmpty { model = try check(m, ["glb"], "GLB") }
        let name = a.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = name?.isEmpty == false ? name! : "3D object"
        let brief = a.string("brief")
        let doc = try await s.studio.act(StudioStep(doing: "Making the 3D object “\(shown)”", done: "Made the 3D object “\(shown)”",
                                                    target: "objects-new"), at: .panel(.objects), callID: id) {
            app.objects3D.newObject3D(name: name?.isEmpty == false ? name : nil, brief: brief, references: refs, concept: picture,
                            conceptSource: picture.map { "From \($0.lastPathComponent)" }, model: model)
        }
        if model != nil {
            let deadline = Date().addingTimeInterval(600)
            while doc.job != nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        var out = "Made the 3D object “\(doc.project.name)”; it's in front.\n" + Object3DTools.stateText(doc)
        if let e = doc.error { out += "\nError: \(e)" }
        return out
    }
}

/// An object agent tool under its Studio name: it runs the real tool of the 3D object in front.
private struct ObjectProxy: AgentTool {
    let template: any AgentTool
    let name: String
    let owner: StudioObjectTools
    var description: String { "On the 3D object in front. " + template.description }
    var parameters: LLMClient.JSONValue { template.parameters }
    var effect: ToolEffect { template.effect }

    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview { try template.preview(args, ctx) }

    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let original = template.name
        let real = try await MainActor.run { try owner.real(original) }
        return try await real.run(args, ctx)
    }
}
