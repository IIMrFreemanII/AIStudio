import AppGraph
import Foundation

/// AIStudio's part of the app graph (MetalGraphics' docs/AppGraph.md): what the app holds as plain values, and the
/// nodes and links they make. The providers in `AIStudioAppCore` (`AIStudioGraphProviders`) read the models into these
/// snapshots; everything here is Foundation and `AppGraph` only, so it is tested without the app.
///
/// | Kind | Id |
/// |---|---|
/// | workflows, workflow, node | `mg://workflows`, `mg://workflow/<tab>`, `mg://workflow/<tab>/node/<node>` |
/// | results, result | `mg://results`, `mg://result/<file>` (the history, newest first, at most `resultLimit`) |
/// | chats, conversation | `mg://chats`, `mg://conversation/<chat>` (AIStudio's own chats, not the agent link's) |
/// | characters, character | `mg://characters`, `mg://character/<id>` |
/// | movies, movie, scene | `mg://movies`, `mg://movie/<id>`, `mg://movie/<id>/scene/<scene>` |
/// | objects, object3d | `mg://objects`, `mg://object3d/<id>` |
package enum AIStudioGraphContent {
    /// The history results the graph lists, newest first.
    package static let resultLimit = 200

    // MARK: - Snapshots

    package struct Workflow: Hashable, Sendable {
        package struct Node: Hashable, Sendable {
            package var id: String
            package var type: String
            package var title: String?
            /// What the editor's card says while it runs ("running 3/20", "done", "failed: …"); empty otherwise.
            package var status: String
            package var collapsed: Bool
            package init(id: String, type: String, title: String? = nil, status: String = "", collapsed: Bool = false) {
                self.id = id; self.type = type; self.title = title; self.status = status; self.collapsed = collapsed
            }
        }

        package struct Output: Hashable, Sendable {
            package var node: String, kind: String, file: String?
            package init(node: String, kind: String, file: String? = nil) { self.node = node; self.kind = kind; self.file = file }
        }

        package struct Link: Hashable, Sendable {
            package var from: String, output: String, to: String, input: String
            package init(from: String, output: String, to: String, input: String) {
                self.from = from; self.output = output; self.to = to; self.input = input
            }
        }

        package var id: UUID
        package var name: String
        package var file: String?
        package var active: Bool
        package var edited: Bool
        package var running: Bool
        package var nodes: [Node]
        package var links: [Link]
        /// The last run's outputs on screen, by the node that made them: the file's name (or "picture").
        package var outputs: [Output]

        package init(id: UUID, name: String, file: String? = nil, active: Bool = false, edited: Bool = false,
                     running: Bool = false, nodes: [Node] = [], links: [Link] = [],
                     outputs: [Output] = []) {
            self.id = id; self.name = name; self.file = file; self.active = active; self.edited = edited
            self.running = running; self.nodes = nodes; self.links = links; self.outputs = outputs
        }
    }

    package struct Result: Hashable, Sendable {
        /// The file's path relative to the output folder (its name, or `<workflow>/<name>`).
        package var file: String
        package var kind: String
        package var prompt: String?
        package var favorite: Bool
        /// The workflow folder it was saved in, which is the workflow's name.
        package var workflow: String?
        package var date: Date
        package init(file: String, kind: String, prompt: String? = nil, favorite: Bool = false, workflow: String? = nil,
                     date: Date = Date(timeIntervalSince1970: 0)) {
            self.file = file; self.kind = kind; self.prompt = prompt; self.favorite = favorite; self.workflow = workflow
            self.date = date
        }
    }

    package struct Chat: Hashable, Sendable {
        package var id: UUID
        package var title: String
        /// chat, coding, studio, object, prompt or character.
        package var type: String
        package var model: String?
        package var turns: Int
        package var streaming: Bool
        package var active: Bool
        package var project: String?
        package var characters: [UUID]
        package var object: UUID?
        package init(id: UUID, title: String, type: String = "chat", model: String? = nil, turns: Int = 0,
                     streaming: Bool = false, active: Bool = false, project: String? = nil, characters: [UUID] = [],
                     object: UUID? = nil) {
            self.id = id; self.title = title; self.type = type; self.model = model; self.turns = turns
            self.streaming = streaming; self.active = active; self.project = project; self.characters = characters
            self.object = object
        }
    }

    package struct Character: Hashable, Sendable {
        package var id: UUID
        package var name: String
        package var age: Int
        package var gender: String
        package var portraits: Int
        package var voice: String
        package init(id: UUID, name: String, age: Int = 0, gender: String = "", portraits: Int = 0, voice: String = "") {
            self.id = id; self.name = name; self.age = age; self.gender = gender; self.portraits = portraits; self.voice = voice
        }
    }

    package struct Movie: Hashable, Sendable {
        package struct Scene: Hashable, Sendable {
            package var id: String
            package var heading: String
            package var shots: Int
            package init(id: String, heading: String, shots: Int = 0) { self.id = id; self.heading = heading; self.shots = shots }
        }

        package var id: UUID
        package var title: String
        package var stage: String
        package var approved: [String]
        package var characters: [String]
        package var scenes: [Scene]
        package var active: Bool
        package var job: String?
        package init(id: UUID, title: String, stage: String = "", approved: [String] = [], characters: [String] = [],
                     scenes: [Scene] = [], active: Bool = false, job: String? = nil) {
            self.id = id; self.title = title; self.stage = stage; self.approved = approved; self.characters = characters
            self.scenes = scenes; self.active = active; self.job = job
        }
    }

    package struct Object3D: Hashable, Sendable {
        package var id: UUID
        package var name: String
        package var versions: Int
        package var current: Int?
        package var concepts: Int
        package var chat: UUID?
        package var active: Bool
        package var job: String?
        package init(id: UUID, name: String, versions: Int = 0, current: Int? = nil, concepts: Int = 0, chat: UUID? = nil,
                     active: Bool = false, job: String? = nil) {
            self.id = id; self.name = name; self.versions = versions; self.current = current; self.concepts = concepts
            self.chat = chat; self.active = active; self.job = job
        }
    }

    // MARK: - Ids

    package static func workflowID(_ id: UUID) -> String { "mg://workflow/\(id.uuidString)" }
    package static func nodeID(_ workflow: UUID, _ node: String) -> String { "\(workflowID(workflow))/node/\(node)" }
    package static func resultID(_ file: String) -> String { "mg://result/\(file)" }
    package static func chatID(_ id: UUID) -> String { "mg://conversation/\(id.uuidString)" }
    package static func characterID(_ id: UUID) -> String { "mg://character/\(id.uuidString)" }
    package static func movieID(_ id: UUID) -> String { "mg://movie/\(id.uuidString)" }
    package static func sceneID(_ movie: UUID, _ scene: String) -> String { "\(movieID(movie))/scene/\(scene)" }
    package static func objectID(_ id: UUID) -> String { "mg://object3d/\(id.uuidString)" }

    // MARK: - Contributions

    /// The open workflows (each node, its wires as `feeds` links, the outputs on screen) and the history's newest
    /// results (at most `resultLimit` of `total`), linked to the open workflow of the same name.
    package static func workflows(_ workflows: [Workflow], results: [Result], total: Int? = nil, into b: inout AppGraphBuilder) {
        b.node("mg://workflows", kind: "workflows", label: "Open workflows", group: "workflows",
               attributes: [("count", "\(workflows.count)")])
        var byName: [String: UUID] = [:]
        for w in workflows {
            let id = workflowID(w.id)
            byName[w.name] = byName[w.name] ?? w.id
            b.node(id, kind: "workflow", label: w.name, group: "workflows", attributes: [
                ("nodes", "\(w.nodes.count)"), ("file", w.file ?? ""), ("active", w.active ? "yes" : ""),
                ("edited", w.edited ? "yes" : ""), ("status", w.running ? "running" : ""),
            ])
            b.edge("mg://workflows", id, "contains")
            for n in w.nodes {
                let nid = nodeID(w.id, n.id)
                b.node(nid, kind: "node", label: n.title.map { $0.isEmpty ? n.type : $0 } ?? n.type, group: "workflow:\(w.id.uuidString)",
                       attributes: [("type", n.type), ("node", n.id), ("status", n.status), ("collapsed", n.collapsed ? "yes" : "")],
                       volatile: ["status"])
                b.edge(id, nid, "contains")
            }
            for l in w.links {
                b.edge(nodeID(w.id, l.from), nodeID(w.id, l.to), "feeds")
            }
            for (i, o) in w.outputs.enumerated() {
                let oid = "\(id)/output/\(i)"
                b.node(oid, kind: "output", label: o.file ?? o.kind, group: "workflow:\(w.id.uuidString)",
                       attributes: [("kind", o.kind), ("node", o.node)])
                b.edge(nodeID(w.id, o.node), oid, "produced")
            }
        }
        let shown = results.prefix(resultLimit)
        let dates = ISO8601DateFormatter()
        b.node("mg://results", kind: "results", label: "Results", group: "results",
               attributes: [("count", "\(total ?? results.count)"), ("listed", "\(shown.count)")])
        for r in shown {
            let id = resultID(r.file)
            b.node(id, kind: "result", label: r.prompt.map { String($0.prefix(80)) } ?? r.file, group: "results", attributes: [
                ("kind", r.kind), ("file", r.file), ("workflow", r.workflow ?? ""), ("favorite", r.favorite ? "yes" : ""),
                ("date", dates.string(from: r.date)),
            ])
            b.edge("mg://results", id, "contains")
            if let workflow = r.workflow, let tab = byName[workflow] { b.edge(workflowID(tab), id, "made") }
        }
        let edited = workflows.filter(\.edited).count
        let running = workflows.filter(\.running).map(\.name)
        b.summary("workflows: \(workflows.count) open (\(edited) edited\(running.isEmpty ? "" : ", running \(running.joined(separator: ", "))")), "
                  + "\(workflows.reduce(0) { $0 + $1.nodes.count }) nodes; results: \(total ?? results.count)")
    }

    /// AIStudio's own chats, linked to the characters they talk as and the 3D object they shape.
    package static func chats(_ chats: [Chat], into b: inout AppGraphBuilder) {
        b.node("mg://chats", kind: "chats", label: "Chats", group: "chats", attributes: [("count", "\(chats.count)")])
        for c in chats {
            let id = chatID(c.id)
            b.node(id, kind: "conversation", label: c.title.isEmpty ? "New Chat" : c.title, group: "chats", attributes: [
                ("type", c.type), ("model", c.model ?? ""), ("turns", "\(c.turns)"), ("status", c.streaming ? "streaming" : ""),
                ("active", c.active ? "yes" : ""), ("project", c.project ?? ""),
            ], volatile: ["status"])
            b.edge("mg://chats", id, "contains")
            for character in c.characters { b.edge(id, characterID(character), "talks_as") }
            if let object = c.object { b.edge(id, objectID(object), "shapes") }
        }
        let streaming = chats.filter(\.streaming).count
        b.summary("chats: \(chats.count) loaded\(streaming > 0 ? ", \(streaming) replying" : "")")
    }

    /// The studios' documents: saved characters, open movies (their scenes and cast) and open 3D objects.
    package static func studios(characters: [Character], movies: [Movie], objects: [Object3D], into b: inout AppGraphBuilder) {
        b.node("mg://characters", kind: "characters", label: "Characters", group: "characters",
               attributes: [("count", "\(characters.count)")])
        for c in characters {
            let id = characterID(c.id)
            b.node(id, kind: "character", label: c.name, group: "characters", attributes: [
                ("age", c.age > 0 ? "\(c.age)" : ""), ("gender", c.gender), ("portraits", "\(c.portraits)"), ("voice", c.voice),
            ])
            b.edge("mg://characters", id, "contains")
        }
        b.node("mg://movies", kind: "movies", label: "Movies", group: "movies", attributes: [("count", "\(movies.count)")])
        for m in movies {
            let id = movieID(m.id)
            b.node(id, kind: "movie", label: m.title.isEmpty ? "Untitled Movie" : m.title, group: "movies", attributes: [
                ("stage", m.stage), ("approved", m.approved.joined(separator: ",")), ("cast", m.characters.joined(separator: ", ")),
                ("scenes", "\(m.scenes.count)"), ("shots", "\(m.scenes.reduce(0) { $0 + $1.shots })"),
                ("active", m.active ? "yes" : ""), ("status", m.job ?? ""),
            ], volatile: ["status"])
            b.edge("mg://movies", id, "contains")
            for s in m.scenes {
                let sid = sceneID(m.id, s.id)
                b.node(sid, kind: "scene", label: s.heading.isEmpty ? s.id : s.heading, group: "movie:\(m.id.uuidString)",
                       attributes: [("scene", s.id), ("shots", "\(s.shots)")])
                b.edge(id, sid, "contains")
            }
        }
        b.node("mg://objects", kind: "objects", label: "3D Objects", group: "objects", attributes: [("count", "\(objects.count)")])
        for o in objects {
            let id = objectID(o.id)
            b.node(id, kind: "object3d", label: o.name.isEmpty ? "Untitled Object" : o.name, group: "objects", attributes: [
                ("versions", "\(o.versions)"), ("current", o.current.map { "\($0)" } ?? ""), ("concepts", "\(o.concepts)"),
                ("active", o.active ? "yes" : ""), ("status", o.job ?? ""),
            ], volatile: ["status"])
            b.edge("mg://objects", id, "contains")
            if let chat = o.chat { b.edge(id, chatID(chat), "has_chat") }
        }
        b.summary("studios: \(characters.count) characters, \(movies.count) movies open, \(objects.count) 3D objects open")
    }
}
