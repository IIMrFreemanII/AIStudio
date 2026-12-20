import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Movie studio's commands (docs/Automation.md ▸ Movies), on the paths its controls take: the Movies panel, the
/// stage rail, each page's fields and buttons, the takes, the timeline, the preview and the export. Every Make button
/// shows the movie's cost sheet first (`gate.*`); nothing paid runs until its Run. Export writes where it is told;
/// Move to Trash asks first.
extension AIStudioAutomation {
    static var moviesCommands: [String: AutomationHost.Command] {
        [
            "movie.inspect": { _ in try moviesInspect() },
            "movie.new": { _ in
                let bridge = try moviesBridge()
                // File ▸ New Movie, as the user makes one.
                if let (menu, index) = menuItem(titled: "New Movie") {
                    NSApp.activate(ignoringOtherApps: true)
                    menu.performActionForItem(at: index)
                } else {
                    bridge.perform(.newMovie)
                }
                return try await moviesSettled()
            },
            "movie.open": { a in
                let bridge = try moviesBridge()
                let id = try movieID(a)
                if a["close"].bool == true {
                    // The row's menu: Close.
                    try did(bridge.perform(.close(id)), "That movie is not open.")
                } else {
                    // A click on its row in the Movies panel.
                    try did(bridge.perform(.open(id)), "No movie with that id (movie.inspect lists them).")
                }
                return try await moviesSettled()
            },
            "movie.stage": { a in
                let bridge = try moviesBridge()
                try did(bridge.doc != nil, "No movie is in front (movie.open).")
                if let s = a["sequence"].string {
                    // The sequence bar's picker ("" for the whole film).
                    try did(bridge.perform(.sequence(s)), "No sequence \(s) (movie.inspect lists them).")
                }
                if let stage = a["stage"].string {
                    // A click on the stage's row on the rail.
                    try did(bridge.perform(.stage(stage)), "\(stage) is locked or not a stage (movie.inspect's stages say which).")
                }
                return try await moviesSettled()
            },
            "movie.set": { a in
                let bridge = try moviesBridge()
                try did(bridge.doc != nil, "No movie is in front (movie.open).")
                try setFields(a, bridge)
                bridge.fieldsChanged()
                return try await moviesSettled()
            },
            "movie.press": { a in
                let bridge = try moviesBridge()
                try did(bridge.doc != nil, "No movie is in front (movie.open).")
                guard let name = a["button"].string else {
                    throw AutomationError("invalid_argument", "movie.press needs button, one of the page's (movie.inspect's buttons).")
                }
                // A page's Make or Approve button; one that makes something opens the cost sheet first (gate.*).
                try did(bridge.perform(.press(name)), "\(name) is off now or not on this page (movie.inspect's buttons say why).")
                return try await moviesSettled()
            },
            "movie.pick": { a in
                let bridge = try moviesBridge()
                guard let doc = bridge.doc else { throw AutomationError("invalid_state", "No movie is in front (movie.open).") }
                guard let owner = a["owner"].string else {
                    throw AutomationError("invalid_argument", "movie.pick needs owner (char:<id>, place:<id>, keyframe:<shot>, clip:<shot>, voice:<id>, line:<shot>:<line>, effects:<shot>, music:<cue>) and take (its id, or its number from 1).")
                }
                let takes = bridge.takes(doc, owner)
                let take: String?
                if let n = a["take"].number { take = takes[safe: Int(n) - 1]?.id.uuidString } else { take = a["take"].string }
                guard let take, takes.contains(where: { $0.id.uuidString == take }) else {
                    throw AutomationError("not_found", "\(owner) has \(takes.count) take(s).")
                }
                switch a["do"].string ?? "choose" {
                // A click on the take; its menu's Open in Viewer and Move to Trash.
                case "choose": try did(bridge.perform(.selectTake(owner, take)), "The movie is busy: takes are chosen once it is done.")
                case "open": try did(bridge.perform(.openTake(owner, take)), "That take's file is missing.")
                case "delete": try did(bridge.perform(.deleteTake(owner, take)), "That take can't be deleted.")
                default: throw AutomationError("invalid_argument", "do is choose, open or delete.")
                }
                return try await moviesSettled()
            },
            "movie.timeline": { a in
                let bridge = try moviesBridge()
                try did(bridge.doc?.stage == .edit, "The timeline is on the Edit page (movie.stage stage: edit).")
                if let shot = a["move"].string {
                    // A clip dragged before another, or past the last ("").
                    try did(bridge.perform(.moveClip(shot, a["before"].string ?? "")), "No clip for shot \(shot) on the timeline.")
                } else if let shot = a["trim"].string {
                    // A clip's edges dragged: seconds trimmed off its start and end.
                    try did(bridge.perform(.trimClip(shot, a["start"].number ?? 0, a["end"].number ?? 0)), "No clip for shot \(shot) on the timeline.")
                } else if let shot = a["transition"].string {
                    // The clip's menu: how it starts.
                    guard let to = a["to"].string, ShotTransition(rawValue: to) != nil else {
                        throw AutomationError("invalid_argument", "to is cut, crossfade, fadeFromBlack or fadeToBlack.")
                    }
                    try did(bridge.perform(.setTransition(shot, to)), "No clip for shot \(shot) on the timeline.")
                } else if let shot = a["select"].string {
                    // A click on the clip: selected, the playhead at its start.
                    try did(bridge.perform(.selectClip(shot)), "No clip for shot \(shot) on the timeline.")
                } else if let zoom = a["zoom"].number {
                    MoviesStore.shared.workspace.zoom = min(max(zoom, 30), 240)
                    bridge.fieldsChanged()
                } else {
                    throw AutomationError("invalid_argument", "movie.timeline needs move (with before), trim (with start, end), transition (with to), select or zoom.")
                }
                return try await moviesSettled()
            },
            "movie.play": { a in
                let bridge = try moviesBridge()
                guard let doc = bridge.doc else { throw AutomationError("invalid_state", "No movie is in front (movie.open).") }
                if let shot = a["clip"].string {
                    // A clip card's play button (Shots): its player plays it.
                    try did(doc.stage == .video && bridge.perform(.playClip(shot)), "No clip card for shot \(shot) on the Shots page.")
                    return try await moviesSettled()
                }
                try did(doc.stage == .edit, "The preview is on the Edit page (movie.stage stage: edit).")
                if let t = a["seek"].number {
                    // A click on the ruler.
                    try did(bridge.perform(.seek(max(0, t))), "The timeline isn't built yet.")
                }
                if let play = a["play"].bool {
                    // The play button, when it isn't already as asked.
                    if play != MoviesStore.shared.workspace.playing {
                        try did(bridge.perform(.togglePlay), "Nothing to play: no shot has a chosen clip yet.")
                    }
                } else if a["seek"].number == nil {
                    try did(bridge.perform(.togglePlay), "Nothing to play: no shot has a chosen clip yet.")
                }
                return try await moviesSettled()
            },
            "movie.export": { a in
                let bridge = try moviesBridge()
                let model = try ready()
                guard let doc = bridge.doc else { throw AutomationError("invalid_state", "No movie is in front (movie.open).") }
                guard let folder = a["folder"].string, !folder.isEmpty else {
                    throw AutomationError("invalid_argument", "movie.export needs folder: where the MP4 goes (the button asks with a save panel).")
                }
                try did(!doc.isBusy, "The movie is busy: wait for it to finish.")
                let codec = MovieComposer.Codec(rawValue: a["codec"].string ?? "h264") ?? .h264
                let dir = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let sequence = a["sequence"].string
                let url = dir.appendingPathComponent(model.moviesModel.exportName(doc, sequence: sequence))
                // Export…'s work once its save panel chose `url`.
                let out = await model.moviesModel.exportMovie(doc, to: url, codec: codec, sequence: sequence)
                try did(out != nil, doc.error ?? "The export failed.")
                var result = try moviesInspect()
                if case .object(var o) = result {
                    o["exported"] = .string(out!.path)
                    result = .object(o)
                }
                return result
            },
            "movie.trash": { a in
                let bridge = try moviesBridge()
                if a["confirm"].bool == true {
                    // The question's Move to Trash.
                    try did(bridge.trashID != nil && bridge.perform(.confirmTrash), "Nothing is asked about (movie.trash with id first).")
                } else if a["cancel"].bool == true {
                    MoviesStore.shared.panel.trashShown = false
                } else {
                    // The row's menu: Move to Trash…, which asks first.
                    try did(bridge.perform(.trash(try movieID(a))), "No movie with that id (movie.inspect lists them).")
                }
                return try await moviesSettled()
            },
        ]
    }

    static func moviesBridge() throws -> MoviesBridge {
        guard let bridge = MoviesBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func movieID(_ a: AutomationValue) throws -> String {
        guard let s = a["id"].string, UUID(uuidString: s) != nil else {
            throw AutomationError("invalid_argument", "This command needs id, a movie's id from movie.inspect.")
        }
        return s
    }

    private static func moviesSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try moviesInspect()
    }

    /// Writes the page's fields as their controls do (a field typed, a slider dragged, a picker or menu chosen).
    private static func setFields(_ a: AutomationValue, _ bridge: MoviesBridge) throws {
        let ws = MoviesStore.shared.workspace
        let strings: [(String, ReferenceWritableKeyPath<MovieWorkspaceModel, String>)] = [
            ("title", \.title), ("idea", \.idea), ("style", \.style), ("aspect", \.aspect), ("budget", \.budget), ("llm", \.llm),
            ("premise", \.premise), ("tone", \.tone), ("theme", \.theme), ("logline", \.logline), ("voiceEngine", \.voiceEngine),
            ("videoEngine", \.videoEngine), ("clipSpeed", \.clipSpeed), ("lipSyncEngine", \.lipSyncEngine), ("codec", \.codec),
            ("transition", \.transition),
        ]
        for (key, path) in strings { if let v = a[key].string { ws[keyPath: path] = v } }
        let bools: [(String, ReferenceWritableKeyPath<MovieWorkspaceModel, Bool>)] = [
            ("critique", \.critique), ("fastPictures", \.fastPictures), ("lipSync", \.lipSync),
            ("burnSubtitles", \.burnSubtitles), ("speakerNames", \.speakerNames),
        ]
        for (key, path) in bools { if let v = a[key].bool { ws[keyPath: path] = v } }
        let numbers: [(String, ReferenceWritableKeyPath<MovieWorkspaceModel, Double>)] = [
            ("length", \.length), ("zoom", \.zoom), ("trimStart", \.trimStart), ("trimEnd", \.trimEnd),
            ("mixDialogue", \.mixDialogue), ("mixEffects", \.mixEffects), ("mixMusic", \.mixMusic), ("mixDuck", \.mixDuck),
        ]
        for (key, path) in numbers { if let v = a[key].number { ws[keyPath: path] = v } }
        // A card's fields: shots by id, characters and places by theirs.
        for s in a["shots"].array ?? [] {
            guard let id = s["id"].string, let item: MovieShotItem = MoviesStore.shared.item("shot:" + id) else {
                throw AutomationError("not_found", "No card for shot \(s["id"].string ?? "?") on this page.")
            }
            if let v = s["framing"].string { item.framing = v }
            if let v = s["camera"].string { item.camera = v }
            if let v = s["keyframePrompt"].string { item.keyframePrompt = v }
            if let v = s["motionPrompt"].string { item.motionPrompt = v }
            if let v = s["sfx"].string { item.sfx = v }
            if let v = s["duration"].number { item.duration = v }
            if let v = s["transition"].string { item.transition = v }
            if let v = s["talking"].bool { item.talking = v }
            if let v = s["continuesPrevious"].bool { item.continuesPrevious = v }
        }
        for c in a["characters"].array ?? [] {
            guard let id = c["id"].string, let item: MovieCharacterItem = MoviesStore.shared.item("char:" + id) else {
                throw AutomationError("not_found", "No card for character \(c["id"].string ?? "?") on this page.")
            }
            if let v = c["name"].string { item.name = v }
            if let v = c["look"].string { item.look = v }
            if let v = c["voice"].string { item.voice = v }
            if let v = c["role"].string { item.role = v }
        }
        for p in a["places"].array ?? [] {
            guard let id = p["id"].string, let item: MoviePlaceItem = MoviesStore.shared.item("place:" + id) else {
                throw AutomationError("not_found", "No card for place \(p["id"].string ?? "?") on this page.")
            }
            if let v = p["name"].string { item.name = v }
            if let v = p["look"].string { item.look = v }
        }
    }

    /// The panel's movies, and the movie in front as its workspace shows it: the stages, the page's title, buttons and
    /// fields, the job, the cost sheet, the shots and the timeline.
    static func moviesInspect() throws -> AutomationValue {
        let bridge = try moviesBridge()
        let store = MoviesStore.shared
        let ws = store.workspace
        let rows: [AutomationValue] = store.ids("movies").compactMap { id in
            guard let r: MovieRowItem = store.item(id) else { return nil }
            return ["id": .string(id), "title": .string(r.title), "detail": .string(r.detail), "open": .bool(r.open), "active": .bool(r.active)]
        }
        var out: [String: AutomationValue] = [
            "movies": .array(rows),
            "trash": store.panel.trashShown ? .string(store.panel.trashTitle) : .null,
            "movie": .null,
        ]
        guard let doc = bridge.doc else { return .object(out) }
        let m = doc.movie
        let stages: [AutomationValue] = store.ids("stages").compactMap { id in
            guard let s: MovieStageItem = store.item(id) else { return nil }
            return ["stage": .string(s.id), "title": .string(s.title), "unlocked": .bool(s.unlocked), "approved": .bool(s.approved),
                    "selected": .bool(s.selected)]
        }
        func button(_ b: MovieButton) -> AutomationValue {
            ["title": .string(b.title), "enabled": .bool(b.enabled), "help": .string(b.help), "shown": .bool(b.shown)]
        }
        let pageButtons: [MovieStage: [(String, MovieButton)]] = [
            .idea: [("writeStory", ws.writeStory)],
            .story: [("rewriteStory", ws.rewriteStory), ("approveStory", ws.approveStory)],
            .script: [("writeScript", ws.writeScript), ("approveScript", ws.approveScript)],
            .shots: [("writeShots", ws.writeShots), ("approveShots", ws.approveShots)],
            .cast: [("makeSheets", ws.makeSheets), ("approveCast", ws.approveCast)],
            .keyframes: [("makeKeyframes", ws.makeKeyframes), ("approveKeyframes", ws.approveKeyframes)],
            .voices: [("makeVoices", ws.makeVoices), ("speakLines", ws.speakLines), ("approveVoices", ws.approveVoices)],
            .sound: [("makeEffects", ws.makeEffects), ("makeMusic", ws.makeMusic), ("approveSound", ws.approveSound)],
            .video: [("makeClips", ws.makeClips), ("finalRender", ws.finalRender), ("approveClips", ws.approveClips)],
            .edit: [("export", ws.export), ("approveEdit", ws.approveEdit)],
        ]
        var buttons: [String: AutomationValue] = [:]
        for (name, b) in pageButtons[doc.stage] ?? [] { buttons[name] = button(b) }
        let index = m.shotIndex
        let shots: [AutomationValue] = doc.scopeShots.map { s in
            ["id": .string(s.id.uuidString), "number": .number(Double((index[s.id] ?? 0) + 1)), "scene": .string(s.scene),
             "framing": .string(s.framing), "duration": .number(s.duration), "keyframes": .number(Double(s.keyframes.count)),
             "clips": .number(Double(s.videos.count)), "sounds": .number(Double(s.sounds.count)), "lines": .number(Double(s.dialogue.count)),
             "trimStart": .number(s.trimStart), "trimEnd": .number(s.trimEnd), "transition": .string(s.transition.rawValue)]
        }
        var movie: [String: AutomationValue] = [
            "id": .string(doc.id.uuidString), "title": .string(m.title), "stage": .string(doc.stage.rawValue),
            "sequence": doc.sequence.map(AutomationValue.string) ?? .null,
            "sequences": .array(m.sequences.map { .string($0.id) }),
            "busy": .bool(doc.isBusy), "job": doc.job.map { .string($0.title) } ?? .null, "error": doc.error.map(AutomationValue.string) ?? .null,
            "gate": bridge.gateOpen ? .string(store.gate.gate.title) : .null,
            "stages": .array(stages),
            "page": ["title": .string(ws.pageTitle), "subtitle": .string(ws.pageSubtitle), "buttons": .object(buttons)],
            "fields": [
                "title": .string(ws.title), "idea": .string(ws.idea), "style": .string(ws.style), "aspect": .string(ws.aspect),
                "length": .number(ws.length), "budget": .string(ws.budget), "llm": .string(ws.llmTitle),
                "premise": .string(ws.premise), "logline": .string(ws.logline), "critique": .bool(ws.critique),
                "fastPictures": .bool(ws.fastPictures), "voiceEngine": .string(ws.voiceEngine), "videoEngine": .string(ws.videoEngine),
                "clipSpeed": .string(ws.clipSpeed), "lipSync": .bool(ws.lipSync), "codec": .string(ws.codec),
                "burnSubtitles": .bool(ws.burnSubtitles), "speakerNames": .bool(ws.speakerNames),
            ],
            "characters": .array(m.characters.map { ["id": .string($0.id), "name": .string($0.name), "sheets": .number(Double($0.sheets.count)),
                                                     "voices": .number(Double($0.voiceSamples.count))] }),
            "scenes": .number(Double(m.scenes.count)),
            "shots": .array(shots),
            "spent": .number(m.costSpent),
            "lastExport": doc.lastExport.map { .string($0.path) } ?? .null,
        ]
        if doc.stage == .edit {
            // Where each clip is on the timeline, in the window: a drag's coordinates.
            let lane = store.frame("movie-timeline-lane")
            let t = ws.timeline
            let clips: [AutomationValue] = t.clips.map { c in
                var v: [String: AutomationValue] = ["shot": .string(c.id), "number": .number(Double(c.number)), "start": .number(c.start),
                                                    "duration": .number(c.duration), "transition": .string(c.transition)]
                if let lane, t.duration > 0 {
                    let x = Double(lane.x) + c.start * Double(lane.z) / t.duration
                    let w = c.duration * Double(lane.z) / t.duration
                    v["frame"] = ["x": .number(x), "y": .number(Double(lane.y)), "width": .number(w), "height": .number(Double(lane.w))]
                }
                return .object(v)
            }
            movie["timeline"] = [
                "duration": .number(t.duration), "position": .number(ws.position), "playing": .bool(ws.playing),
                "zoom": .number(ws.zoom), "selected": .string(ws.selectedClip), "clock": .string(ws.clock),
                "clips": .array(clips), "sounds": .number(Double(t.sounds.count)), "buildError": .string(ws.buildError),
            ]
        }
        out["movie"] = .object(movie)
        return .object(out)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
