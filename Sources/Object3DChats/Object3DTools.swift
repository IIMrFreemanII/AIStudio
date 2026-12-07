import Agent
import AIStudioLibrary
import Foundation
import LLMClient
import MLXDiffusionCore
import MovieCore
import PromptStudio
import Render3D
import Retopo
import RetopoIO
import Objects3D
import Viewer3D
import ChatKit

/// The object agent's tools and instructions. Numbers (references, concepts, versions, pins) are 1-based, as the user
/// sees them. Tools that touch the object run on the main actor; renders run off it.
package enum Object3DTools {
    // MARK: tools

    /// Pins looked at in this reply (resolve_pin answers for the version it was last looked at on).
    @MainActor private final class Focus { var pinVersion: Int? }

    @MainActor package static func tools(objects: Objects3DModel, doc: Object3DDocument, chat: ChatDocument) -> [any AgentTool] {
        let focus = Focus()
        func obj(_ props: [String: LLMClient.JSONValue], _ required: [String] = []) -> LLMClient.JSONValue {
            .object(["type": .string("object"), "properties": .object(props), "required": .array(required.map { .string($0) })])
        }
        func str(_ d: String) -> LLMClient.JSONValue { .object(["type": .string("string"), "description": .string(d)]) }
        func int(_ d: String, min: Int? = nil, max: Int? = nil) -> LLMClient.JSONValue {
            var o: [String: LLMClient.JSONValue] = ["type": .string("integer"), "description": .string(d)]
            if let min { o["minimum"] = .number(Double(min)) }
            if let max { o["maximum"] = .number(Double(max)) }
            return .object(o)
        }
        func num(_ d: String) -> LLMClient.JSONValue { .object(["type": .string("number"), "description": .string(d)]) }
        func bool(_ d: String) -> LLMClient.JSONValue { .object(["type": .string("boolean"), "description": .string(d)]) }
        func oneOf(_ values: [String], _ d: String) -> LLMClient.JSONValue {
            .object(["type": .string("string"), "enum": .array(values.map { .string($0) }), "description": .string(d)])
        }
        func ints(_ d: String) -> LLMClient.JSONValue {
            .object(["type": .string("array"), "items": .object(["type": .string("integer")]), "description": .string(d)])
        }
        let cost = " The user sees a cost sheet first when the job is over their Ask-over line, and may decline."
        let sideNote = " Sides: front, left (the object's profile facing left), back, right."
        let sideNames = Object3DViewSide.allCases.map(\.rawValue)
        let declined = "The user declined the cost sheet: nothing was done. Stop and ask what to change."

        // The main-actor reads the tools share.
        func references(_ args: ToolArgs) async throws -> [UUID] {
            try await MainActor.run {
                guard let numbers = args.raw["references"] as? [Any] else {
                    return doc.project.references.prefix(4).map(\.id)
                }
                return try numbers.map { n in
                    guard let i = (n as? Int) ?? (n as? Double).map(Int.init) ?? Int("\(n)"),
                          doc.project.references.indices.contains(i - 1)
                    else { throw ToolError("There is no reference \(n). References are numbered 1…\(doc.project.references.count).") }
                    return doc.project.references[i - 1].id
                }
            }
        }
        func version(_ args: ToolArgs, key: String = "version") async throws -> Object3DVersion {
            try await MainActor.run {
                if let n = args.int(key) {
                    guard let v = doc.project.version(n) else { throw ToolError("There is no version v\(n).") }
                    return v
                }
                guard let v = doc.project.currentVersion else { throw ToolError("There is no model yet: make one with make_model.") }
                return v
            }
        }
        /// The version's GLB when it's on disk.
        @MainActor func renderableGLB(_ v: Object3DVersion) -> URL? {
            let glb = doc.glbURL(v)
            return FileManager.default.fileExists(atPath: glb.path) ? glb : nil
        }
        /// The views of a version as a JPEG data URL (rendered off the main actor).
        func views(_ v: Object3DVersion) async throws -> String {
            guard Model3DOffscreen.renderer != nil else { throw ToolError(Model3DOffscreen.unsupported) }
            guard let glb = await MainActor.run(body: { renderableGLB(v) }) else {
                throw ToolError("v\(v.number) has no GLB to render.")
            }
            let url = await Task.detached { Object3DRender.views(glb: glb).flatMap { MediaFrames.dataURL($0, maxSide: 1280) } }.value
            guard let url else { throw ToolError("v\(v.number) can't be rendered: the GLB doesn't load.") }
            return url
        }
        func pictureGrid(_ files: [URL], labels: [String]) async -> String? {
            await Task.detached { Object3DRender.pictures(files, labels: labels).flatMap { MediaFrames.dataURL($0, maxSide: 1280) } }.value
        }
        /// Object3DError → a plain tool error; a stop stays a stop.
        func job<T>(_ body: () async throws -> T) async throws -> T {
            do { return try await body() }
            catch let e as Object3DError { throw ToolError(e.message) }
        }
        let makeParams = obj([
            "faces": int("Face count of the mesh, default 40000.", min: 1000, max: 300_000),
            "texture": bool("Paint a texture, default true."),
            "texture_size": oneOf(["2048", "4096"], "Texture size in pixels, default 2048."),
        ])

        return [
            HelperTool(name: "object_state", effect: .read,
                       description: "The object now: name, brief, references, concepts (which is chosen), versions (which is shown), the shown version's pins, what it has cost and the user's Ask-over line.",
                       parameters: obj([:]),
                       preview: { _ in ToolPreview(kind: .read, title: "Reading the object") },
                       run: { _ in ToolOutput(await MainActor.run { stateText(doc) }) }),

            HelperTool(name: "look", effect: .read,
                       description: "Shows the user's reference pictures or the concepts as a numbered grid, or the object's views (front, left, back, right) labelled by side, to look at them.",
                       parameters: obj(["what": oneOf(["references", "concepts", "views"], "Which pictures."),
                                        "numbers": ints("Only these numbers (default: all, up to 12). Not used for views.")], ["what"]),
                       preview: { a in ToolPreview(kind: .read, title: "Looking at the \(a.string("what") ?? "pictures")") },
                       run: { args in
                           let what = args.string("what") ?? ""
                           guard ["references", "concepts", "views"].contains(what) else {
                               throw ToolError("what must be \"references\", \"concepts\" or \"views\".")
                           }
                           if what == "views" {
                               let (current, files, lines): ([AIStudioLibrary.Object3DView], [URL], [String]) = await MainActor.run {
                                   let current = doc.project.views
                                   let lines = Object3DViewSide.allCases.map { side -> String in
                                       if let v = doc.project.view(side) { return "\(side.title): \(v.method.title)" }
                                       return side == .front ? "Front: empty (the concept is used)" : "\(side.title): empty"
                                   }
                                   return (current, current.map { doc.url($0.file) }, lines)
                               }
                               guard !current.isEmpty else { return ToolOutput("There are no views yet. make_views draws them.") }
                               let image = await pictureGrid(files, labels: current.map(\.side.title))
                               return ToolOutput(lines.joined(separator: "\n"), images: image.map { [$0] } ?? [])
                           }
                           let (all, files): ([Object3DPicture], [URL]) = await MainActor.run {
                               let p = what == "references" ? doc.project.references : doc.project.concepts
                               return (p, p.map { doc.url($0.file) })
                           }
                           guard !all.isEmpty else { return ToolOutput("There are no \(what) yet.") }
                           var numbers = (args.raw["numbers"] as? [Any])?.compactMap { ($0 as? Int) ?? ($0 as? Double).map(Int.init) } ?? []
                           if numbers.isEmpty { numbers = Array(1...min(all.count, 12)) }
                           guard numbers.allSatisfy({ all.indices.contains($0 - 1) }) else {
                               throw ToolError("There are only \(all.count) \(what): numbers run 1…\(all.count).")
                           }
                           let chosen = await MainActor.run { doc.project.chosenConcept }
                           let lines = numbers.map { n in
                               "\(n). \(brief(all[n - 1].source))" + (all[n - 1].id == chosen && what == "concepts" ? " (chosen)" : "")
                           }
                           let image = await pictureGrid(numbers.map { files[$0 - 1] }, labels: numbers.map(String.init))
                           return ToolOutput(lines.joined(separator: "\n"), images: image.map { [$0] } ?? [])
                       }),

            HelperTool(name: "set_brief", effect: .studio,
                       description: "Sets the object's brief: what it is, for what (game prop, film prop), its style and real size. Shown to you with every reply.",
                       parameters: obj(["brief": str("The brief, a sentence or two.")], ["brief"]),
                       preview: { _ in ToolPreview(kind: .run, title: "Setting the brief") },
                       run: { args in
                           let text = try args.required("brief").trimmingCharacters(in: .whitespacesAndNewlines)
                           guard !text.isEmpty else { throw ToolError("the brief is empty") }
                           await MainActor.run { doc.project.brief = text; objects.saveObject3D(doc) }
                           return ToolOutput("Brief set.")
                       }),

            HelperTool(name: "draw_concepts", effect: .studio,
                       description: "Draws 1–4 concept pictures of the object (MiniMax H3 Image), added to the concepts, for the user to choose from. The references you list are passed to the drawing model as <Picture 1>, <Picture 2>… in that order; name them in the prompt." + cost,
                       parameters: obj(["prompt": str("The full description of the picture (one whole object, white background, see the instructions)."),
                                        "count": int("How many, 1–4, default 3.", min: 1, max: 4),
                                        "references": ints("Reference numbers to pass as pictures (default: the first up to 4).")], ["prompt"]),
                       preview: { a in ToolPreview(kind: .run, title: "Drawing \(a.int("count") ?? 3) concepts") },
                       run: { args in
                           let prompt = try args.required("prompt")
                           let count = min(max(args.int("count") ?? 3, 1), 4)
                           let refs = try await references(args)
                           let (before, spent) = await MainActor.run { (doc.project.concepts.count, doc.project.costSpent) }
                           guard let made = try await job({ try await objects.drawConcepts(doc, prompt: prompt, count: count, references: refs, base: nil) })
                           else { return ToolOutput(declined) }
                           return await conceptResult(doc, made: made, before: before, spent: spent, verb: "Drew")
                       }),

            HelperTool(name: "change_concept", effect: .studio,
                       description: "Draws a changed version of a concept as one new concept, which becomes the chosen one. The concept being changed is passed first as <Picture 1> (then the references, as <Picture 2>…); describe the whole changed object in the prompt and name <Picture 1>." + cost,
                       parameters: obj(["prompt": str("The full description of the changed object, naming <Picture 1> as the concept being changed."),
                                        "concept": int("The concept number to change (default: the chosen one)."),
                                        "references": ints("Reference numbers to pass after it (default: none).")], ["prompt"]),
                       preview: { _ in ToolPreview(kind: .run, title: "Changing a concept") },
                       run: { args in
                           let prompt = try args.required("prompt")
                           let refs: [UUID] = args.raw["references"] == nil ? [] : try await references(args)
                           let (base, number, before, spent): (UUID, Int, Int, Double) = try await MainActor.run {
                               let list = doc.project.concepts
                               let i: Int
                               if let n = args.int("concept") {
                                   guard list.indices.contains(n - 1) else { throw ToolError("There is no concept \(n).") }
                                   i = n - 1
                               } else if let c = doc.project.chosenConcept, let k = list.firstIndex(where: { $0.id == c }) {
                                   i = k
                               } else {
                                   throw ToolError("There is no concept to change: draw concepts first.")
                               }
                               return (list[i].id, i + 1, list.count, doc.project.costSpent)
                           }
                           guard let made = try await job({ try await objects.drawConcepts(doc, prompt: prompt, count: 1, references: refs, base: base) })
                           else { return ToolOutput(declined) }
                           var out = await conceptResult(doc, made: made, before: before, spent: spent, verb: "Changed concept \(number) into")
                           out.text += " It is now the chosen concept."
                           return out
                       }),

            HelperTool(name: "choose_concept", effect: .studio,
                       description: "Chooses the concept the model is made from.",
                       parameters: obj(["concept": int("The concept number.")], ["concept"]),
                       preview: { a in ToolPreview(kind: .run, title: "Choosing concept \(a.int("concept") ?? 0)") },
                       run: { args in
                           guard let n = args.int("concept") else { throw ToolError("missing \"concept\"") }
                           try await MainActor.run {
                               guard doc.project.concepts.indices.contains(n - 1) else {
                                   throw ToolError("There is no concept \(n). There are \(doc.project.concepts.count).")
                               }
                               objects.chooseConcept(doc.project.concepts[n - 1].id, in: doc)
                           }
                           return ToolOutput("Concept \(n) is chosen.")
                       }),

            HelperTool(name: "make_views", effect: .studio,
                       description: "Draws pictures of the object from other sides, from the chosen concept (else the first reference), into the Views slots (replacing what's there). With multi-view on, make_model and retexture send them to Hunyuan3D-2mv so the back and sides aren't guessed. method qwen (default, Qwen Edit with a camera-angle LoRA: clean and consistent; three views cost about $0.07 from cold, most of it the GPU starting), h3_image (MiniMax H3 Image), mv_adapter (all views in one pass, less clean)." + sideNote + cost,
                       parameters: obj([
                           "sides": .object(["type": .string("array"),
                                             "items": .object(["type": .string("string"), "enum": .array(sideNames.map { .string($0) })]),
                                             "description": .string("Which views, default [\"left\", \"back\", \"right\"].")]),
                           "method": oneOf(["qwen", "h3_image", "mv_adapter"], "How to draw them, default qwen."),
                       ]),
                       preview: { a in
                           let n = (a.raw["sides"] as? [Any])?.count ?? 3
                           return ToolPreview(kind: .run, title: "Drawing \(n) views")
                       },
                       run: { args in
                           var sides: [Object3DViewSide] = [.left, .back, .right]
                           if let list = args.raw["sides"] as? [Any] {
                               sides = try list.map { item in
                                   guard let s = item as? String, let side = Object3DViewSide(rawValue: s) else {
                                       throw ToolError("sides must be from: \(sideNames.joined(separator: ", ")).")
                                   }
                                   return side
                               }
                           }
                           let methods: [String: Object3DViewMethod] = ["qwen": .qwen, "h3_image": .h3Image, "mv_adapter": .mvAdapter]
                           let method: Object3DViewMethod
                           if let m = args.string("method") {
                               guard let found = methods[m] else { throw ToolError("method must be qwen, h3_image or mv_adapter.") }
                               method = found
                           } else { method = .qwen }
                           let spent = await MainActor.run { doc.project.costSpent }
                           guard let made = try await job({ try await objects.makeViewsNow(doc, method: method, sides: sides) })
                           else { return ToolOutput(declined) }
                           let (current, files, usd, on): ([AIStudioLibrary.Object3DView], [URL], Double, Bool) = await MainActor.run {
                               (doc.project.views, doc.project.views.map { doc.url($0.file) },
                                max(doc.project.costSpent - spent, 0), doc.project.multiView)
                           }
                           let image = await pictureGrid(files, labels: current.map(\.side.title))
                           let text = "Made the \(joinNames(made.map { $0.side.rawValue })) views with \(method.title) (≈\(CostEstimate.format(usd))). "
                               + "Look at them: each must be the same object turned, with nothing added or lost. "
                               + (on ? "Multi-view is on: make_model and retexture use them."
                                     : "Redo a bad one, then set_multi_view on before make_model.")
                           return ToolOutput(text, images: image.map { [$0] } ?? [])
                       }),

            HelperTool(name: "use_as_view", effect: .studio,
                       description: "Puts one of the user's reference pictures, or a concept, in a Views slot (for photos of the real object's sides, or the concept as the front)." + sideNote,
                       parameters: obj(["side": oneOf(sideNames, "Which side."),
                                        "reference": int("The reference number."),
                                        "concept": int("The concept number.")], ["side"]),
                       preview: { a in ToolPreview(kind: .run, title: "Setting the \(a.string("side") ?? "") view") },
                       run: { args in
                           let side = try sideArg(args)
                           let ref = args.int("reference"), con = args.int("concept")
                           guard (ref == nil) != (con == nil) else { throw ToolError("Give a reference or a concept number.") }
                           return try await MainActor.run {
                               if let n = ref {
                                   guard doc.project.references.indices.contains(n - 1) else {
                                       throw ToolError("There is no reference \(n). There are \(doc.project.references.count).")
                                   }
                                   objects.setOwnView(doc.url(doc.project.references[n - 1].file), side: side, in: doc)
                                   return ToolOutput("The \(side.rawValue) view is now reference \(n).")
                               }
                               let n = con ?? 0
                               guard doc.project.concepts.indices.contains(n - 1) else {
                                   throw ToolError("There is no concept \(n). There are \(doc.project.concepts.count).")
                               }
                               objects.useConceptAsView(doc.project.concepts[n - 1].id, side: side, in: doc)
                               return ToolOutput("The \(side.rawValue) view is now concept \(n).")
                           }
                       }),

            HelperTool(name: "remove_view", effect: .studio,
                       description: "Empties a Views slot." + sideNote,
                       parameters: obj(["side": oneOf(sideNames, "Which side.")], ["side"]),
                       preview: { a in ToolPreview(kind: .run, title: "Removing the \(a.string("side") ?? "") view") },
                       run: { args in
                           let side = try sideArg(args)
                           return await MainActor.run {
                               guard doc.project.view(side) != nil else { return ToolOutput("There is no \(side.rawValue) view.") }
                               objects.removeView(side, from: doc)
                               return ToolOutput("Removed the \(side.rawValue) view.")
                           }
                       }),

            HelperTool(name: "set_multi_view", effect: .studio,
                       description: "Turns multi-view on or off. On: make_model and retexture send the side views with the front (Hunyuan3D-2mv), and new concepts are drawn straight from the front.",
                       parameters: obj(["on": bool("On or off.")], ["on"]),
                       preview: { a in ToolPreview(kind: .run, title: "Turning multi-view \(a.bool("on") ? "on" : "off")") },
                       run: { args in
                           guard args.raw["on"] != nil else { throw ToolError("missing \"on\"") }
                           let on = args.bool("on")
                           return try await MainActor.run {
                               let sides = doc.project.sideViews.map { $0.side.rawValue }
                               if on, sides.isEmpty { throw ToolError("There are no side views: make_views or use_as_view first.") }
                               objects.setMultiView(on, in: doc)
                               return ToolOutput(on ? "Multi-view is on: make_model and retexture send the front plus \(joinNames(sides))."
                                                    : "Multi-view is off.")
                           }
                       }),

            HelperTool(name: "make_model", effect: .studio,
                       description: "Makes a textured 3D mesh (Hunyuan3D 2.1) from the chosen concept (else the first reference) as a new version, and shows it from four sides, textured and clay. About $0.09 from cold. With multi-view on (set_multi_view) it models from the front plus the side views (Hunyuan3D-2mv), about $0.11." + cost,
                       parameters: makeParams,
                       preview: { _ in ToolPreview(kind: .run, title: "Making the 3D model") },
                       run: { args in
                           let s = try settings(args)
                           guard let v = try await job({ try await objects.makeModelNow(doc, settings: s) }) else { return ToolOutput(declined) }
                           return ToolOutput("\(versionLine(v))\(fromViews(v)). Judge it from the views now.", images: [try await views(v)],
                                             attachments: await MainActor.run { cardFiles(doc, v) })
                       }),

            HelperTool(name: "retexture", effect: .studio,
                       description: "Paints a new texture on the shown version's mesh from the chosen concept, as a new version, and shows it. The shape stays. With multi-view on (set_multi_view) it models from the front plus the side views (Hunyuan3D-2mv), about $0.11." + cost,
                       parameters: makeParams,
                       preview: { _ in ToolPreview(kind: .run, title: "Retexturing the model") },
                       run: { args in
                           let s = try settings(args)
                           guard let v = try await job({ try await objects.retextureNow(doc, settings: s) }) else { return ToolOutput(declined) }
                           return ToolOutput("\(versionLine(v))\(fromViews(v)). Judge it from the views now.", images: [try await views(v)],
                                             attachments: await MainActor.run { cardFiles(doc, v) })
                       }),

            HelperTool(name: "adjust", effect: .studio,
                       description: "Mesh tools on the shown version, as one new version (a fraction of a cent): real size, rotation, pivot, face count. Several changes at once make one version." + cost,
                       parameters: obj([
                           "height_cm": num("Scale so the object measures this many centimetres along size_axis."),
                           "size_axis": oneOf(["height", "width", "depth", "longest"], "Which size height_cm sets, default height."),
                           "rotate_x": num("Degrees about X, a multiple of 90."), "rotate_y": num("Degrees about Y, a multiple of 90."),
                           "rotate_z": num("Degrees about Z, a multiple of 90."),
                           "pivot": oneOf(["keep", "bottom", "center", "ground"], "Where the origin goes: bottom so it stands on the ground."),
                           "faces": int("Reduce to about this many faces."),
                       ]),
                       preview: { _ in ToolPreview(kind: .run, title: "Adjusting the model") },
                       run: { args in
                           var a = Object3DAdjust()
                           if let h = args.raw["height_cm"].flatMap({ ($0 as? Double) ?? ($0 as? Int).map(Double.init) ?? Double("\($0)") }) {
                               guard h > 0 else { throw ToolError("height_cm must be above 0.") }
                               a.size = h / 100
                           }
                           if let axis = args.string("size_axis") {
                               guard ["height", "width", "depth", "longest"].contains(axis) else { throw ToolError("size_axis must be height, width, depth or longest.") }
                               a.sizeAxis = axis
                           }
                           var turn: [Double] = []
                           for k in ["rotate_x", "rotate_y", "rotate_z"] {
                               let d = args.raw[k].flatMap { ($0 as? Double) ?? ($0 as? Int).map(Double.init) ?? Double("\($0)") } ?? 0
                               guard d.truncatingRemainder(dividingBy: 90) == 0 else { throw ToolError("\(k) must be a multiple of 90 degrees.") }
                               turn.append(d)
                           }
                           a.rotate = turn
                           if let p = args.string("pivot") {
                               guard ["keep", "bottom", "center", "ground"].contains(p) else { throw ToolError("pivot must be keep, bottom, center or ground.") }
                               a.pivot = p
                           }
                           a.faces = max(args.int("faces") ?? 0, 0)
                           guard !a.isEmpty else { throw ToolError("Nothing to change: give a height, a rotation, a pivot or a face count.") }
                           guard let v = try await job({ try await objects.adjustNow(doc, a) }) else { return ToolOutput(declined) }
                           return ToolOutput("\(versionLine(v, cost: false)) (\(a.summary)).", images: [try await views(v)],
                                             attachments: await MainActor.run { cardFiles(doc, v) })
                       }),

            HelperTool(name: "remesh", effect: .studio,
                       description: "Remeshes the shown version into clean quads with our own retopology on this Mac (free, a few seconds), the texture and a normal map baked across, as a new version. Above about 5,000 quads the shape stays close; below that small details become the normal map and very thin parts can be lost, so judge it after. symmetry auto mirrors one half when the model is symmetric (characters, most props). For sculpting, subdivision or engines that want quads; the GLB keeps quads as triangle pairs, export_glb with format obj gives real quads.",
                       parameters: obj([
                           "quads": int("Target quad count.", min: 500, max: 50_000),
                           "sharp_edges": bool("Keep sharp edges sharp, default true."),
                           "normal_map": bool("Bake a normal map for the small details, default true."),
                           "hard_surface": bool("Quad edge loops follow the model's creases and normals are split across them, for props, weapons, vehicles, furniture and other hard-surface objects. Default false."),
                           "support_loops": bool("With hard_surface: an extra edge loop beside each crease on both sides, so edges stay sharp under subdivision (for a subdivision or sculpt base). Default false."),
                           "triangles": bool("Export plain triangles instead of quad pairs, for game engines that don't use quads. Default false."),
                           "symmetry": oneOf(["off", "auto", "x", "y", "z"], "Mirror plane: auto finds one; x left–right, y top–bottom, z front–back. Default off."),
                           "character_loops": bool("Find face and body loops (eyes, mouth, folds, neck, shoulders, elbows, knees) first and make quad edge loops follow them, for animation-ready topology on characters. Default false. The shown version's guide loops (drawn or from find_loops) are always used. The face then gets extra quads automatically."),
                           "layout": oneOf(["even", "patches"], "even (default): robust, more poles. patches (beta): four-sided patches traced from the direction field, long clean edge loops and poles only where the shape needs them; falls back to even when the model can't be split, and the version's note says so."),
                           "adaptive": oneOf(["off", "some", "strong"], "Smaller quads where the surface curves and on thin parts, larger on flat areas; the total stays the same. Default off. Detail stamps the user painted on the shown version are always used."),
                       ], ["quads"]),
                       preview: { _ in ToolPreview(kind: .run, title: "Remeshing into quads") },
                       run: { args in
                           guard let q = args.int("quads"), RetopoSettings.quadRange.contains(q) else {
                               throw ToolError("quads must be between 500 and 50,000.")
                           }
                           var s = RetopoSettings(targetQuads: q)
                           s.sharpEdges = ToolArgs.flag(args.raw["sharp_edges"]) ?? true
                           s.normalMap = ToolArgs.flag(args.raw["normal_map"]) ?? true
                           s.hardSurface = ToolArgs.flag(args.raw["hard_surface"]) ?? false
                           s.supportLoops = ToolArgs.flag(args.raw["support_loops"]) ?? false
                           s.triangles = ToolArgs.flag(args.raw["triangles"]) ?? false
                           if let sym = args.string("symmetry") {
                               guard let choice = SymmetryChoice(rawValue: sym) else {
                                   throw ToolError("symmetry must be off, auto, x, y or z.")
                               }
                               s.symmetry = choice
                           }
                           s.characterLoops = ToolArgs.flag(args.raw["character_loops"]) ?? false
                           if let l = args.string("layout") {
                               switch l {
                               case "even": s.layout = .field
                               case "patches": s.layout = .patches
                               default: throw ToolError("layout must be even or patches.")
                               }
                           }
                           if let a = args.string("adaptive") {
                               switch a {
                               case "off": s.adaptive = 0
                               case "some": s.adaptive = 0.4
                               case "strong": s.adaptive = 0.8
                               default: throw ToolError("adaptive must be off, some or strong.")
                               }
                           }
                           let settings = s
                           let v = try await job({ try await objects.remeshNow(doc, settings) })
                           let loops = v.guides?.count ?? 0
                           var loopText = loops == 0 ? " No guide loops were used." : " \(loops) guide loop\(loops == 1 ? "" : "s") used."
                           if let d = v.density, !d.isEmpty { loopText += " \(d.count) detail stamp\(d.count == 1 ? "" : "s") used." }
                           return ToolOutput("\(versionLine(v, cost: false)) (\(v.note)).\(loopText)", images: [try await views(v)],
                                             attachments: await MainActor.run { cardFiles(doc, v) })
                       }),

            HelperTool(name: "find_loops", effect: .studio,
                       description: "Finds face and body loops (eyes, mouth, nose-to-mouth folds, neck, shoulders, elbows, knees) on the shown version of a character, on this Mac, free, and stores them as its guide loops (the ones the user drew stay). A following remesh makes quad edge loops follow them. Needs a character that faces +Z.",
                       parameters: obj([:]),
                       preview: { _ in ToolPreview(kind: .run, title: "Finding face and body loops") },
                       run: { _ in
                           let number = try await version(ToolArgs([:])).number
                           let found = try await job({ try await objects.findLoops(doc) })
                           guard found.guides.count > 0 else {
                               return ToolOutput("No face or body found on v\(number) (it may not be a character, or it may not face +Z).")
                           }
                           return ToolOutput("Found \(found.guides.count) loop\(found.guides.count == 1 ? "" : "s") on v\(number): \(found.guides.labels.joined(separator: ", ")).")
                       }),

            HelperTool(name: "clear_detail", effect: .studio,
                       description: "Removes all detail stamps (the places the user painted for more or fewer quads) from the shown version.",
                       parameters: obj([:]),
                       preview: { _ in ToolPreview(kind: .run, title: "Clearing detail stamps") },
                       run: { _ in
                           try await MainActor.run {
                               guard let number = doc.project.currentVersion?.number else { throw ToolError("There is no model yet.") }
                               let n = doc.project.density(of: number).count
                               objects.clearDetail(doc)
                               return ToolOutput(n == 0 ? "v\(number) had no detail stamps." : "Removed \(n) detail stamp\(n == 1 ? "" : "s") from v\(number).")
                           }
                       }),

            HelperTool(name: "clear_loops", effect: .studio,
                       description: "Removes all guide loops (drawn and found) from the shown version.",
                       parameters: obj([:]),
                       preview: { _ in ToolPreview(kind: .run, title: "Clearing guide loops") },
                       run: { _ in
                           try await MainActor.run {
                               guard let number = doc.project.currentVersion?.number else { throw ToolError("There is no model yet.") }
                               let n = doc.project.guides(of: number).count
                               objects.clearGuides(doc)
                               return ToolOutput(n == 0 ? "v\(number) had no guide loops." : "Removed \(n) guide loop\(n == 1 ? "" : "s") from v\(number).")
                           }
                       }),

            HelperTool(name: "judge_model", effect: .read,
                       description: "Shows a version from four sides, textured (top row) and clay (bottom row), with its numbers and open pins, to judge it.",
                       parameters: obj(["version": int("Version number (default: the shown one).")]),
                       preview: { _ in ToolPreview(kind: .read, title: "Looking at the model") },
                       run: { args in
                           let v = try await version(args)
                           let image = try await views(v)
                           let open = v.pins.enumerated().filter { !$0.element.resolved }
                               .map { "\($0.offset + 1). \($0.element.note)" }
                           var text = "\(versionLine(v)), \(v.textured == true ? "textured" : "plain")."
                           text += open.isEmpty ? " No open pins." : " Open pins: " + open.joined(separator: "; ") + "."
                           text += " Check: does the shape match the concept? holes, melted or fused parts, floating bits, smeared or stretched texture, a plausible back side, right proportions."
                           return ToolOutput(text, images: [image])
                       }),

            HelperTool(name: "look_at_pin", effect: .read,
                       description: "A close look at one of the user's pins on a version (default: the shown one): the spot ringed in red, the whole model in the corner, and the user's note.",
                       parameters: obj(["pin": int("The pin number."), "version": int("Version number (default: the shown one).")], ["pin"]),
                       preview: { a in ToolPreview(kind: .read, title: "Looking at pin \(a.int("pin") ?? 0)") },
                       run: { args in
                           guard let n = args.int("pin") else { throw ToolError("missing \"pin\"") }
                           let v = try await version(args)
                           guard v.pins.indices.contains(n - 1) else {
                               throw ToolError("v\(v.number) has \(v.pins.count) pin\(v.pins.count == 1 ? "" : "s"): there is no pin \(n).")
                           }
                           guard Model3DOffscreen.renderer != nil else { throw ToolError(Model3DOffscreen.unsupported) }
                           guard let glb = await MainActor.run(body: { renderableGLB(v) }) else { throw ToolError("v\(v.number) has no GLB to render.") }
                           let pin = v.pins[n - 1]
                           await MainActor.run { focus.pinVersion = v.number }
                           let url = await Task.detached { Object3DRender.pin(glb: glb, pin: pin).flatMap { MediaFrames.dataURL($0, maxSide: 1280) } }.value
                           guard let url else { throw ToolError("The pin can't be rendered: the GLB doesn't load.") }
                           return ToolOutput("Pin \(n) on v\(v.number) (\(pin.resolved ? "resolved" : "open")): \(pin.note.isEmpty ? "(no note)" : pin.note)",
                                             images: [url])
                       }),

            HelperTool(name: "resolve_pin", effect: .studio,
                       description: "Marks a pin resolved once you have fixed it; the note says how. The pin is on the version you last looked at (or the one you name).",
                       parameters: obj(["pin": int("The pin number."), "note": str("What fixed it (appended to the pin's note)."),
                                        "version": int("The version the pin is on (default: the last one you looked at a pin on, else the shown one).")],
                                       ["pin"]),
                       preview: { a in ToolPreview(kind: .run, title: "Resolving pin \(a.int("pin") ?? 0)") },
                       run: { args in
                           guard let n = args.int("pin") else { throw ToolError("missing \"pin\"") }
                           return try await MainActor.run {
                               guard let number = args.int("version") ?? focus.pinVersion ?? doc.project.currentVersion?.number,
                                     doc.project.version(number) != nil else { throw ToolError("There is no model yet.") }
                               var pins = doc.project.pins(of: number)
                               guard pins.indices.contains(n - 1) else {
                                   throw ToolError("v\(number) has \(pins.count) pin\(pins.count == 1 ? "" : "s"): there is no pin \(n).")
                               }
                               pins[n - 1].resolved = true
                               if let note = args.string("note")?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                                   pins[n - 1].note += (pins[n - 1].note.isEmpty ? "" : " — ") + "fixed: \(note)"
                               }
                               doc.project.setPins(pins, of: number)
                               objects.saveObject3D(doc)
                               return ToolOutput("Pin \(n) on v\(number) is resolved.")
                           }
                       }),

            HelperTool(name: "show_version", effect: .studio,
                       description: "Shows a version in the workspace; the next change continues from it.",
                       parameters: obj(["version": int("The version number.")], ["version"]),
                       preview: { a in ToolPreview(kind: .run, title: "Showing v\(a.int("version") ?? 0)") },
                       run: { args in
                           guard let n = args.int("version") else { throw ToolError("missing \"version\"") }
                           try await MainActor.run {
                               guard doc.project.version(n) != nil else { throw ToolError("There is no version v\(n).") }
                               objects.showVersion(n, in: doc)
                           }
                           return ToolOutput("v\(n) is shown. New changes continue from it.")
                       }),

            HelperTool(name: "export_glb", effect: .studio,
                       description: "Copies a version's GLB to the object's export folder as \"<name> v<n>.glb\" and gives its path (default: the shown version). With format obj it writes \"<name> v<n>.obj\" with its material and textures instead; a quad remesh keeps real quads there.",
                       parameters: obj(["version": int("The version number (default: the shown one)."),
                                        "format": oneOf(["glb", "obj"], "glb (default) or obj.")]),
                       preview: { a in ToolPreview(kind: .run, title: a.string("format") == "obj" ? "Exporting the OBJ" : "Exporting the GLB") },
                       run: { args in
                           let v = try await version(args)
                           let format = args.string("format") ?? "glb"
                           guard ["glb", "obj"].contains(format) else { throw ToolError("format must be glb or obj.") }
                           if format == "obj" {
                               return try await MainActor.run {
                                   let folder = doc.folder.appendingPathComponent("export", isDirectory: true)
                                   let dest = folder.appendingPathComponent("\(fileName(doc)) v\(v.number).obj")
                                   do {
                                       try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                                       let s = try Model3DOBJ.write(glb: doc.glbURL(v), to: dest)
                                       return ToolOutput("Exported v\(v.number) to \(dest.path) (\(s.quads) quads, \(s.triangles) triangles; \(s.files.count) files with the material and textures).")
                                   } catch {
                                       throw ToolError("Couldn't export v\(v.number): \(error.localizedDescription)")
                                   }
                               }
                           }
                           return try await MainActor.run {
                               let folder = doc.folder.appendingPathComponent("export", isDirectory: true)
                               let dest = folder.appendingPathComponent("\(fileName(doc)) v\(v.number).glb")
                               do {
                                   try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                                   try objects.exportGLB(doc, version: v.number, to: dest)
                               } catch {
                                   throw ToolError("Couldn't export v\(v.number): \(error.localizedDescription)")
                               }
                               return ToolOutput("Exported v\(v.number) to \(dest.path)")
                           }
                       }),

            HelperTool(name: "set_view", effect: .studio,
                       description: "Sets how the workspace viewer and your renders look: view mode (textured; clay, wireframe, normals for shape; base_color, roughness, metallic, ao, uv_checker to inspect the material and UVs), environment, lights, ground shadow, ray tracing and lens effects (depth of field focused on the model, bloom, vignette). Only what you give changes.",
                       parameters: obj([
                           "mode": oneOf(Model3DViewMode.allCases.map(\.rawValue), "The view mode."),
                           "environment": oneOf(BundledEnvironment.allCases.map(\.rawValue), "The environment light and reflections."),
                           "lights": oneOf(LightRig.allCases.map(\.rawValue), "The light rig (none = environment only)."),
                           "ground": bool("The shadow on the ground."),
                           "ray_tracing": bool("Ray-traced shadows, occlusion and reflections (needs a GPU with ray tracing)."),
                           "depth_of_field": bool("Depth of field focused on the model."),
                           "bloom": bool("A soft glow around bright parts."),
                           "vignette": bool("Darker corners."),
                       ]),
                       preview: { _ in ToolPreview(kind: .run, title: "Setting the view") },
                       run: { args in
                           func choice<T: RawRepresentable & CaseIterable>(_ key: String, _ type: T.Type) throws -> T? where T.RawValue == String {
                               guard let v = args.string(key) else { return nil }
                               guard let t = T.allCases.first(where: { $0.rawValue == v }) else {
                                   throw ToolError("\(key) must be one of: \(T.allCases.map(\.rawValue).joined(separator: ", ")).")
                               }
                               return t
                           }
                           let mode = try choice("mode", Model3DViewMode.self)
                           let environment = try choice("environment", BundledEnvironment.self)
                           let rig = try choice("lights", LightRig.self)
                           func flag(_ key: String) -> Bool? { ToolArgs.flag(args.raw[key]) }
                           let ground = flag("ground"), tracing = flag("ray_tracing"), dof = flag("depth_of_field")
                           let bloom = flag("bloom"), vignette = flag("vignette")
                           guard mode != nil || environment != nil || rig != nil || ground != nil || tracing != nil
                                   || dof != nil || bloom != nil || vignette != nil else {
                               throw ToolError("Nothing to change: give a mode, an environment, lights or an on/off setting.")
                           }
                           return await MainActor.run {
                               if let mode { doc.viewMode = mode }
                               var l = doc.lighting
                               if let environment { l.environment = environment }
                               if let rig { l.rig = rig }
                               if let ground { l.ground = ground }
                               if let tracing { l.rayTracing = tracing }
                               if let dof { l.depthOfField = dof }
                               if let bloom { l.bloom = bloom }
                               if let vignette { l.vignette = vignette }
                               doc.lighting = l
                               return ToolOutput("View: \(Object3DPresent.viewText(doc.viewMode, doc.lighting)).")
                           }
                       }),

            HelperTool(name: "set_camera", effect: .studio,
                       description: "Moves the workspace viewer's camera around the model (and sets the camera your next renders use). Only what you give changes.",
                       parameters: obj([
                           "side": oneOf(["front", "back", "left", "right", "top", "three-quarter"], "Show this side of the object (easier than azimuth and elevation, which it replaces)."),
                           "azimuth": num("Which side faces you: degrees around from the front. 0 the front, 90 the object's right side, -90 its left side, 180 the back."),
                           "elevation": num("Degrees up, -89…89; 15 is a usual three-quarter view, 90 almost straight down."),
                           "zoom": num("1 shows the whole model, 2 twice as close, 0.25…8."),
                           "frame": bool("Back to the default view (45° around, 15° up, zoom 1)."),
                       ]),
                       preview: { _ in ToolPreview(kind: .run, title: "Moving the camera") },
                       run: { args in
                           let named = try side(args)
                           let azimuth = named?.azimuth ?? number(args, "azimuth"), elevation = named?.elevation ?? number(args, "elevation")
                           let zoom = number(args, "zoom")
                           let frame = args.bool("frame")
                           guard azimuth != nil || elevation != nil || zoom != nil || frame else {
                               throw ToolError("Nothing to change: give a side, an azimuth, an elevation, a zoom or frame: true.")
                           }
                           return await MainActor.run {
                               let base = frame ? CameraShot() : currentShot(doc)
                               let shot = CameraShot(azimuth: azimuth ?? base.azimuth, elevation: elevation ?? base.elevation,
                                                     zoom: zoom ?? base.zoom)
                               doc.cameraShot = shot
                               let moved = doc.viewHandle.move(to: shot)
                               return ToolOutput("Camera: \(Object3DPresent.cameraText(shot))." + (moved ? " The viewer moved." : ""))
                           }
                       }),

            HelperTool(name: "render_still", effect: .studio,
                       description: "Renders a picture of a version on this Mac (free), as it looks in the viewer now (view mode, environment, lights, camera), into the object's renders folder, and shows it to you. PNG or EXR (linear HDR); the camera arguments apply to this picture only. To show a side or the back, pass side.",
                       parameters: obj([
                           "version": int("The version number (default: the shown one)."),
                           "size": oneOf(["512", "1024", "2048", "4096"], "The long side in pixels, default 2048."),
                           "aspect": oneOf(Object3DPresent.aspectNames, "The picture's shape, default 1:1."),
                           "format": oneOf(["png", "exr"], "Default png."),
                           "background": oneOf(Object3DPresent.Background.allCases.map(\.rawValue), "Default transparent (PNG only; EXR keeps its alpha)."),
                           "side": oneOf(["front", "back", "left", "right", "top", "three-quarter"], "Show this side of the object in this picture (easier than azimuth and elevation, which it replaces)."),
                           "azimuth": num("Which side to show, for this picture only: degrees around from the front. 0 the front, 90 the object's right side, -90 its left side, 180 the back."),
                           "elevation": num("Degrees up, -89…89, for this picture only; 15 is a usual three-quarter view."),
                           "zoom": num("For this picture only: 1 shows the whole model, 2 twice as close, 0.25…8."),
                       ]),
                       preview: { _ in ToolPreview(kind: .run, title: "Rendering a still") },
                       run: { args in
                           let v = try await version(args)
                           let size = args.string("size") ?? "2048"
                           guard ["512", "1024", "2048", "4096"].contains(size), let long = Int(size) else {
                               throw ToolError("size must be \"512\", \"1024\", \"2048\" or \"4096\".")
                           }
                           let aspect = args.string("aspect") ?? "1:1"
                           guard let (width, height) = Object3DPresent.aspectSize(long: long, aspect: aspect) else {
                               throw ToolError("aspect must be one of: \(Object3DPresent.aspectNames.joined(separator: ", ")).")
                           }
                           let formatName = args.string("format") ?? "png"
                           guard formatName == "png" || formatName == "exr" else { throw ToolError("format must be \"png\" or \"exr\".") }
                           let backgroundName = args.string("background") ?? "transparent"
                           guard let background = Object3DPresent.Background(rawValue: backgroundName) else {
                               throw ToolError("background must be one of: \(Object3DPresent.Background.allCases.map(\.rawValue).joined(separator: ", ")).")
                           }
                           let named = try side(args)
                           let azimuth = named?.azimuth ?? number(args, "azimuth"), elevation = named?.elevation ?? number(args, "elevation")
                           let zoom = number(args, "zoom")
                           guard Model3DOffscreen.renderer != nil else { throw ToolError(Model3DOffscreen.unsupported) }
                           let plan: (glb: URL, camera: Object3DPresent.StillCamera, mode: Model3DViewMode, lighting: Model3DLighting,
                                      dest: URL, cameraText: String?) = try await MainActor.run {
                               guard let glb = renderableGLB(v) else { throw ToolError("v\(v.number) has no GLB to render.") }
                               let camera: Object3DPresent.StillCamera
                               var text: String?
                               if azimuth != nil || elevation != nil || zoom != nil {
                                   let base = currentShot(doc)
                                   let shot = CameraShot(azimuth: azimuth ?? base.azimuth, elevation: elevation ?? base.elevation,
                                                         zoom: zoom ?? base.zoom)
                                   camera = .shot(shot)
                                   text = Object3DPresent.cameraText(shot)
                               } else if v.number == doc.project.currentVersion?.number, let live = doc.viewHandle.camera {
                                   camera = .camera(live)
                               } else {
                                   let shot = currentShot(doc)
                                   camera = .shot(shot)
                                   text = Object3DPresent.cameraText(shot)
                               }
                               let dest = Object3DPresent.nextFile(in: doc.folder.appendingPathComponent("renders", isDirectory: true),
                                                                   base: "\(fileName(doc)) v\(v.number) still", ext: formatName)
                               return (glb, camera, doc.viewMode, doc.lighting, dest, text)
                           }
                           let format: Model3DStill.Format = formatName == "png" ? .png : .exr
                           let made = try await Task.detached(priority: .userInitiated) { () throws -> (String?, Double) in
                               let still = try Object3DPresent.still(glb: plan.glb, camera: plan.camera, width: width, height: height,
                                                                     mode: plan.mode, lighting: plan.lighting, format: format,
                                                                     background: background, to: plan.dest)
                               return (MediaFrames.dataURL(still.preview, maxSide: 1280), still.seconds)
                           }.value
                           let seconds = String(format: "%.1f", made.1)
                           return ToolOutput("Still of v\(v.number): \(width)×\(height) \(formatName.uppercased()), "
                                             + "\(Object3DPresent.viewText(plan.mode, plan.lighting)), camera \(plan.cameraText ?? "the viewer's"), "
                                             + "rendered in \(seconds) s → \(plan.dest.path). Look at it before you call it done.",
                                             images: made.0.map { [$0] } ?? [])
                       }),

            HelperTool(name: "render_turntable", effect: .studio,
                       description: "Renders an MP4 of a version turning once around, on this Mac (free), with the viewer's current view mode, environment, lights, elevation and zoom; it starts at the camera's azimuth. Into the object's renders folder.",
                       parameters: obj([
                           "version": int("The version number (default: the shown one)."),
                           "size": oneOf(["512", "1024", "2160"], "Width and height in pixels, default 1024."),
                           "seconds": int("Length, 1…20, default 6.", min: 1, max: 20),
                           "background": oneOf(["dark", "white"], "Default dark."),
                       ]),
                       preview: { _ in ToolPreview(kind: .run, title: "Rendering a turntable") },
                       run: { args in
                           let v = try await version(args)
                           let sizeName = args.string("size") ?? "1024"
                           guard ["512", "1024", "2160"].contains(sizeName), let size = Int(sizeName) else {
                               throw ToolError("size must be \"512\", \"1024\" or \"2160\".")
                           }
                           let seconds = args.int("seconds") ?? 6
                           guard (1...20).contains(seconds) else { throw ToolError("seconds must be between 1 and 20.") }
                           let backgroundName = args.string("background") ?? "dark"
                           guard let background = ["dark": Object3DPresent.Background.dark, "white": .white][backgroundName]?.color else {
                               throw ToolError("background must be \"dark\" or \"white\".")
                           }
                           guard Model3DOffscreen.renderer != nil else { throw ToolError(Model3DOffscreen.unsupported) }
                           let plan: (glb: URL, shot: CameraShot, mode: Model3DViewMode, lighting: Model3DLighting,
                                      dest: URL, number: Int) = try await MainActor.run {
                               guard let glb = renderableGLB(v) else { throw ToolError("v\(v.number) has no GLB to render.") }
                               guard !doc.isBusy else { throw ToolError("Another job is running for this object; wait for it.") }
                               doc.job = Object3DJob(title: "Turntable", detail: "0%")
                               let dest = Object3DPresent.nextFile(in: doc.folder.appendingPathComponent("renders", isDirectory: true),
                                                                   base: "\(fileName(doc)) v\(v.number) turntable", ext: "mp4")
                               let k = Int(dest.deletingPathExtension().lastPathComponent.split(separator: " ").last ?? "") ?? 1
                               return (glb, currentShot(doc), doc.viewMode, doc.lighting, dest, k)
                           }
                           let start = Date()
                           do {
                               try FileManager.default.createDirectory(at: plan.dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                               try await Model3DTurntable.export(glb: plan.glb, to: plan.dest, size: size, seconds: Double(seconds),
                                                                 mode: plan.mode, lighting: plan.lighting, shot: plan.shot,
                                                                 background: background) { fraction in
                                   Task { @MainActor in doc.job?.detail = "\(Int(fraction * 100))%" }
                               }
                           } catch {
                               await MainActor.run { doc.job = nil }
                               throw error
                           }
                           await MainActor.run { doc.job = nil }
                           let took = String(format: "%.1f", Date().timeIntervalSince(start))
                           let copy: URL? = await MainActor.run {
                               let fm = FileManager.default
                               let folder = fm.temporaryDirectory.appendingPathComponent("aistudio-3d-cards", isDirectory: true)
                               let name = "\(doc.project.id.uuidString.prefix(8).lowercased())-v\(v.number)-turntable-\(plan.number).mp4"
                               let dest = folder.appendingPathComponent(name)
                               do {
                                   try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                                   try? fm.removeItem(at: dest)
                                   try fm.copyItem(at: plan.dest, to: dest)
                                   return dest
                               } catch { return nil }
                           }
                           return ToolOutput("Turntable of v\(v.number): \(size)×\(size), \(seconds) s at \(Model3DTurntable.fps) fps, "
                                             + "\(Object3DPresent.viewText(plan.mode, plan.lighting)), rendered in \(took) s → \(plan.dest.path)",
                                             attachments: copy.map { [$0] } ?? [])
                       }),
        ]
    }

    /// `side` (front, back, left, right, top, three-quarter) as azimuth and elevation, so a model needn't work out
    /// the angles' signs; nil when not given. Throws for an unknown side.
    static let sides: [String: (azimuth: Float, elevation: Float)] = [
        "front": (0, 0), "right": (90, 0), "back": (180, 0), "left": (-90, 0), "top": (0, 89), "three-quarter": (45, 15),
    ]

    static func side(_ args: ToolArgs) throws -> (azimuth: Float, elevation: Float)? {
        guard let raw = args.string("side")?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        guard let a = sides[raw] else {
            throw ToolError("side must be one of: front, back, left, right, top, three-quarter.")
        }
        return a
    }

    /// The number argument however it was written; nil when absent or not a number.
    private static func number(_ args: ToolArgs, _ key: String) -> Float? {
        switch args.raw[key] {
        case let d as Double: return Float(d)
        case let i as Int: return Float(i)
        case let s as String: return Float(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// The object's name made safe for a file name ("object" when empty).
    @MainActor private static func fileName(_ doc: Object3DDocument) -> String {
        let name = doc.project.name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n"))
            .joined(separator: "-").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "object" : name
    }

    /// The camera the agent and renders start from: the live viewer's, else the agent's last, else the default.
    @MainActor private static func currentShot(_ doc: Object3DDocument) -> CameraShot {
        doc.viewHandle.orbit.map(CameraShot.init) ?? doc.cameraShot ?? CameraShot()
    }

    /// "left, back and right".
    private static func joinNames(_ names: [String]) -> String {
        names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1] : names.joined()
    }

    /// ", from the front, left, back and right views" for a version made from several views, else "".
    private static func fromViews(_ v: Object3DVersion) -> String {
        guard let pv = v.pictureViews, pv.count > 1 else { return "" }
        return ", from the \(joinNames(pv)) views"
    }

    private static func sideArg(_ args: ToolArgs) throws -> Object3DViewSide {
        guard let s = args.string("side"), let side = Object3DViewSide(rawValue: s) else {
            throw ToolError("side must be one of: \(Object3DViewSide.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return side
    }

    private static func versionLine(_ v: Object3DVersion, cost: Bool = true) -> String {
        var s = "v\(v.number): \(countText(v)), \(sizeText(v.size))"
        if cost, let c = v.costUSD { s += ", \(CostEstimate.format(c))" }
        return s
    }
    private static func settings(_ args: ToolArgs) throws -> Object3DMakeSettings {
        var s = Object3DMakeSettings()
        if let f = args.int("faces") {
            guard (1000...300_000).contains(f) else { throw ToolError("faces must be between 1,000 and 300,000.") }
            s.faces = f
        }
        if args.raw["texture"] != nil { s.texture = args.bool("texture") }
        if let t = args.string("texture_size") {
            guard ["2048", "4096"].contains(t) else { throw ToolError("texture_size must be \"2048\" or \"4096\".") }
            s.textureSize = t
        }
        return s
    }

    /// The grid of new concepts and the sentence about them.
    @MainActor private static func conceptResult(_ doc: Object3DDocument, made: [Object3DPicture], before: Int, spent: Double,
                                                  verb: String) async -> ToolOutput {
        let numbers = made.compactMap { m in doc.project.concepts.firstIndex { $0.id == m.id }.map { $0 + 1 } }
        let files = made.map { doc.url($0.file) }
        let image = await Task.detached { Object3DRender.pictures(files, labels: numbers.map(String.init)).flatMap { MediaFrames.dataURL($0, maxSide: 1280) } }.value
        let range = numbers.count > 1 ? "concepts \(numbers.first ?? 0)–\(numbers.last ?? 0)" : "concept \(numbers.first ?? 0)"
        let usd = max(doc.project.costSpent - spent, 0)
        return ToolOutput("\(verb) \(range) (≈\(CostEstimate.format(usd))). Ask the user which to model, unless they asked you to choose.",
                          images: image.map { [$0] } ?? [])
    }

    // MARK: state

    /// "5,000 quads" for a quad remesh, else "40,000 faces".
    private static func countText(_ v: Object3DVersion) -> String {
        if let q = v.quads { return "\(faces(q)) quads" }
        return "\(faces(v.faces)) faces"
    }

    /// "40,000".
    private static func faces(_ n: Int?) -> String {
        guard let n else { return "?" }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// "61 cm high, 52 wide, 38 deep": height first and named, since on 2026-12-02 the agent read "105 × 199 × 123 cm"
    /// as 105 cm tall.
    private static func sizeText(_ size: [Double]?) -> String {
        guard let s = size, s.count == 3 else { return "size unknown" }
        func cm(_ v: Double) -> String { v * 100 >= 100 ? String(Int((v * 100).rounded())) : String(format: "%.1f", v * 100) }
        return "\(cm(s[1])) cm high, \(cm(s[0])) wide, \(cm(s[2])) deep"
    }

    private static func brief(_ s: String?, _ limit: Int = 80) -> String {
        let t = (s ?? "picture").replacingOccurrences(of: "\n", with: " ")
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    /// The user's Ask-over line (the same setting as `Objects3DModel.objectAskOver`).
    private static var askOver: Double {
        UserDefaults.standard.object(forKey: Objects3DModel.objectAskOverKey) != nil
            ? UserDefaults.standard.double(forKey: Objects3DModel.objectAskOverKey) : Objects3DModel.objectAskOverDefault
    }

    /// What `object_state` returns and the instructions end with.
    @MainActor package static func stateText(_ doc: Object3DDocument) -> String {
        let p = doc.project
        var out = ["Object: \(p.name)", "Brief: \(p.brief.isEmpty ? "(none yet)" : p.brief)"]
        out.append(p.references.isEmpty ? "References: none." : "References:")
        for (i, r) in p.references.enumerated() { out.append("\(i + 1). \(brief(r.source))") }
        out.append(p.concepts.isEmpty ? "Concepts: none." : "Concepts:")
        for (i, c) in p.concepts.enumerated() { out.append("\(i + 1). \(brief(c.source))" + (c.id == p.chosenConcept ? " (chosen)" : "")) }
        if p.views.isEmpty, !p.multiView {
            out.append("Views: none; multi-view off.")
        } else {
            let parts = Object3DViewSide.allCases.map { side in "\(side.rawValue) (\(p.view(side)?.method.title ?? "empty"))" }
            out.append("Views: " + parts.joined(separator: ", ") + "; multi-view \(p.multiView ? "on" : "off").")
        }
        out.append(p.versions.isEmpty ? "Versions: none." : "Versions:")
        let shown = p.currentVersion?.number
        for v in p.versions {
            var s = "v\(v.number) — \(v.origin.rawValue)"
            if !v.note.isEmpty { s += ", \(v.note)" }
            s += ", \(countText(v)), \(sizeText(v.size)), \(v.textured == true ? "textured" : "plain")"
            if let pv = v.pictureViews, pv.count > 1 { s += ", from \(pv.count) views" }
            if let parent = v.parent { s += ", from v\(parent)" }
            if v.number == shown { s += " (shown)" }
            out.append(s)
        }
        if let shown {
            let pins = p.pins(of: shown)
            if !pins.isEmpty {
                out.append("Pins on v\(shown):")
                for (i, pin) in pins.enumerated() { out.append("\(i + 1). \(brief(pin.note, 120)) (\(pin.resolved ? "resolved" : "open"))") }
            }
            let others = p.versions.filter { $0.number != shown }.compactMap { v -> String? in
                let open = v.pins.filter { !$0.resolved }.count
                return open > 0 ? "v\(v.number) (\(open))" : nil
            }
            if !others.isEmpty { out.append("Open pins on other versions: " + others.joined(separator: ", ") + ".") }
        }
        out.append("View: \(Object3DPresent.viewText(doc.viewMode, doc.lighting)).")
        out.append("Camera: \(Object3DPresent.cameraText(currentShot(doc))).")
        out.append("Spent so far: \(CostEstimate.format(p.costSpent)).")
        let line = askOver
        out.append(line <= 0 ? "Every job shows the user a cost sheet first."
                             : "Jobs over \(CostEstimate.format(line)) show the user a cost sheet first.")
        return out.joined(separator: "\n")
    }

    /// Copies of a version's GLB (and its USDZ) under a name unique to the object and version, "<first 8 of the object id, lowercased>-v<n>.glb",
    /// in a temp folder, for a tool result's attachments (the chat copies them into its files and shows a 3D card).
    @MainActor static func cardFiles(_ doc: Object3DDocument, _ v: Object3DVersion) -> [URL] {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("aistudio-3d-cards", isDirectory: true)
        let base = "\(doc.project.id.uuidString.prefix(8).lowercased())-v\(v.number)"
        func copy(_ src: URL, _ ext: String) -> URL? {
            let dest = folder.appendingPathComponent(base + "." + ext)
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: src, to: dest)
                return dest
            } catch { return nil }
        }
        guard let glb = copy(doc.glbURL(v), "glb") else { return [] }
        return [glb] + (doc.usdzURL(v).flatMap { copy($0, "usdz") }.map { [$0] } ?? [])
    }

    // MARK: instructions

    /// The instructions from "How the work goes:" through the costs, with each tool name written through `prefix`
    /// (the Studio agent passes "object_"; names already starting with object_ stay as they are).
    package static func guide(_ prefix: String = "") -> String {
        func n(_ s: String) -> String { s.hasPrefix("object_") ? s : prefix + s }
        return """
        How the work goes:
        1. No concept yet: \(n("set_brief")) from what they said, then \(n("draw_concepts")) (2–3) from the brief and the references. If they dropped a picture and a concept is already chosen, don't redraw unless asked. Look at what came back, then ask which to model, or pick one yourself if they told you to.
        2. \(n("make_model")) from the chosen concept, then \(n("judge_model")) and say plainly what is wrong (holes, melted or fused parts, floating bits, smeared or stretched texture, an odd back side, wrong proportions). Do not call a model good because it was made.
        3. Fix what is wrong. The shape is wrong: \(n("change_concept")), then \(n("make_model")). Only the look is wrong: \(n("change_concept")), then \(n("retexture")). Size, pivot, face count or turning: \(n("adjust")). Hunyuan3D cannot edit one area of a mesh, so every fix remakes the texture or the whole model; say which you did.
        4. Multi-view, when the back or sides would be guessed (animals, characters, vehicles, anything whose back differs from its front) or the user has pictures of the sides: \(n("make_views")) (qwen) from the chosen concept, \(n("look")) at the views and redo a bad side, \(n("set_multi_view")) on, then \(n("make_model")). Their own side photos go in with \(n("use_as_view")). On simple objects generated views change little, so don't add them unasked.
        5. Game prep, when asked or at the end: real-world size (from the brief, or ask), pivot "bottom" so it stands on the ground, faces (props 5k–20k, hero objects 20k–60k), then \(n("export_glb")) and give the path. For clean quad topology (sculpting, subdivision, an engine that wants quads): \(n("remesh")) is free and runs on the Mac in seconds; use symmetry auto for characters and symmetric props, hard_surface true for manufactured objects with crisp edges (props, weapons, vehicles, furniture) plus support_loops when the model will be subdivided, and 5k+ quads to keep the shape, then \(n("export_glb")) format obj. Guide loops make the quad edge loops follow them: the user can draw them on the model, and on a character \(n("find_loops")) then \(n("remesh")) is the way to get animation-ready topology (eyes, mouth, neck, joints ringed by edge loops); \(n("clear_loops")) removes them. Adaptive "some" on \(n("remesh")) suits organic models and characters (more quads where there is detail), and with character loops the face gets extra quads automatically; detail stamps the user painted are always used and \(n("clear_detail")) removes them.
        6. Showing it, when asked: \(n("set_view")) (view mode, environment, lights, ground shadow, ray tracing, effects) and \(n("set_camera")) (degrees around from the front, degrees up, zoom), then \(n("render_still")) (PNG or EXR, into the object's renders folder) or \(n("render_turntable")) (MP4). They render on this Mac and cost nothing. Look at each still before calling it done. To check a texture: \(n("set_view")) mode base_color (colour only), roughness or uv_checker (seams, stretching), \(n("render_still")), then set the mode back to textured.

        Concept pictures are the input of Hunyuan3D, so write each prompt for that: exactly one whole object, centred, three-quarter view from slightly above, plain white background, soft even light, no ground shadow, no text, nothing else in the frame; describe its materials and colours. The user's references go to the drawing model as <Picture 1>, <Picture 2>… in the order you list them (\(n("change_concept")): the concept being changed is <Picture 1>); name them in the prompt, like "the style and materials of <Picture 1>". With multi-view on, ask for a straight front view instead of three-quarter.

        Pins are the user's notes on spots of a version. For each open pin: \(n("look_at_pin")), fix it, then \(n("resolve_pin")) with a short note of what you did. Pins stay on the version they were put on, so name that version if you have moved on.

        Costs: a mesh is about $0.09 from cold, concept pictures a few cents each, mesh tools a fraction of a cent, a set of three views about $0.07 from cold. When a job is over the user's Ask-over line they see a cost sheet and may decline. If a tool says they declined, stop and ask what to change; don't retry. Don't spend on something the user didn't ask for: one concept round (one draw call), one model, then judge. Don't add up a total spend in your replies: the tools' figures leave out your own language model's GPU time, which is often the larger part, and the app shows the real cost.
        """
    }

    @MainActor static func systemPrompt(_ doc: Object3DDocument) -> String {
        """
        You help one person make one 3D object for a game or a film prop. You work inside the 3D object workspace of an app: the user sees the 3D view, the pictures and the versions in the panel beside this chat, and can drop pictures in and pin notes on spots of the model. Your tools change that same object.

        \(guide())

        Keep replies short. Number things as the user sees them: versions v1, v2, concepts and pins by number. Use object_state when you need the current picture of the object; it is repeated below.

        Now:
        \(stateText(doc))
        """ + InstructionFiles.appSection()
    }
}
