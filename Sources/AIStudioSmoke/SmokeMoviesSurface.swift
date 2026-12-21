import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MGDesign
import MovieCore
import MovieStudio
import StudioAgent

extension SmokeTest {
    /// The Movie studio on MetalGraphics (MGStudios): File ▸ New Movie puts a movie in front, drawn in the window's
    /// tree with its panel row and rail; the Idea page's fields write the movie (the length snaps to its steps); a locked
    /// stage, Write Story with no idea, a cost sheet with none up, a take that isn't there, an export with no clip and
    /// play with nothing to play are refused; every page shows with its Studio agent anchors on a movie given a scene,
    /// a character and shots; the Studio agent's scroll request brings the last shot's card into view; a shot card's
    /// field writes the shot; with no clip the Edit page plays, exports and reorders nothing; Move to Trash asks, then deletes
    /// the movie the check made. Nothing is generated: `--smoke-movie` makes everything on the fake GPU server.
    @MainActor
    static func checkMoviesSurface(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard MoviesBridge.current != nil else { return check(false, "the window has a movies bridge") }
        let movies = model.moviesModel
        var made: [UUID] = []
        defer { for id in made where movies.movieSummaries.contains(where: { $0.id == id }) { movies.deleteMovie(id) } }
        func refuses(_ name: String, _ args: AutomationValue, _ code: String) async {
            do {
                _ = try await commands[name]!(args)
                check(false, "\(name) refuses \(args)")
            } catch let error as AutomationError {
                check(error.code == code, "\(name) refuses \(args) (\(error.code): \(error.message))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        func anchored(_ names: [String]) async -> Bool {
            for _ in 0..<60 {
                if names.allSatisfy({ MGTestAnchors.frame($0) != nil }) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        // A new movie, from the menu: in front, drawn by the tree.
        var r = await run("movie.new", .object([:]))
        guard let newDoc = movies.activeMovie, let id = r?["movie"]["id"].string, id == newDoc.id.uuidString else {
            return check(false, "File ▸ New Movie puts a new movie in front")
        }
        made.append(newDoc.id)
        check(r?["movie"]["stage"].string == "idea" && r?["movies"].array?.contains(where: { $0["id"].string == id && $0["active"].bool == true }) == true,
              "File ▸ New Movie: the movie is in front on its Idea page, its row selected in the Movies panel")
        check(await anchored(["movie-view", "movie-stage-idea", "movie-idea", "movie-length", "movie-budget", "movie-write-story"]),
              "the workspace's Studio agent anchors come from the tree's frames")

        // Closed and opened again from its row.
        r = await run("movie.open", ["id": .string(id), "close": true])
        check(movies.activeMovie == nil && r?["movie"] == .null && r?["movies"].array?.first { $0["id"].string == id }?["open"].bool == false,
              "its row's Close closes it, and the window's centre goes back")
        r = await run("movie.open", ["id": .string(id)])
        check(movies.activeMovie?.id == newDoc.id, "a click on its row opens it again")
        guard let doc = movies.activeMovie else { return }
        r = await run("movie.inspect", .object([:]))
        check(r?["movie"]["stages"].array?.count == MovieStage.allCases.count && r?["movie"]["page"]["title"].string == "Idea",
              "movie.inspect: the rail's stages and the page in front")

        // The Idea page's fields write the movie, as its controls do.
        r = await run("movie.set", ["title": "Smoke Harbour", "idea": "", "length": 47, "aspect": "vertical", "budget": "12.5"])
        check(doc.movie.title == "Smoke Harbour" && doc.movie.targetSeconds == 45 && doc.movie.aspect == .vertical && doc.movie.budget == 12.5,
              "the title, the length (snapped to 15 s steps), the shape and the budget land in the movie: \(doc.movie.targetSeconds) s")
        check(r?["movie"]["page"]["buttons"]["writeStory"]["enabled"].bool == false, "with no idea, Write Story is off")
        await refuses("movie.press", ["button": "writeStory"], "invalid_state")
        await refuses("movie.stage", ["stage": "story"], "invalid_state")
        await refuses("gate.run", .object([:]), "invalid_state")
        await refuses("movie.pick", ["owner": "char:nobody", "take": 1], "not_found")

        // A movie with a scene, a character and shots, every stage approved: each page shows, with its anchors.
        let sid = "s1"
        doc.movie.idea = "A harbour at dawn."
        doc.movie.characters = [MovieCharacter(id: "mara", name: "Mara", look: "tall, red coat", voice: "low, warm")]
        doc.movie.locations = [MovieLocation(id: "harbour", name: "Harbour", look: "fog, cranes")]
        doc.movie.scenes = [MovieScene(id: sid, heading: "EXT. HARBOUR – DAWN", sequence: MovieSequence.wholeFilm.id)]
        doc.movie.shots = (0..<12).map { i in Shot(scene: sid, duration: 4, framing: "WS \(i + 1)") }
        for stage in MovieStage.allCases where stage != .edit { doc.approve(stage) }
        let first = doc.movie.shots[0].id.uuidString, last = doc.movie.shots[11].id.uuidString
        let pages: [(String, [String])] = [
            ("story", ["movie-stage-story", "movie-approve-story", "movie-premise", "movie-outline", "movie-character-bible"]),
            ("script", ["movie-write-script", "movie-approve-script"]),
            ("shots", ["movie-write-shots", "movie-approve-shots", "movie-shot-card", "movie-shot:" + first]),
            ("cast", ["movie-make-sheets", "movie-fast-pictures", "movie-approve-cast", "movie-cast:mara", "movie-place:harbour"]),
            ("keyframes", ["movie-make-keyframes", "movie-approve-keyframes", "movie-keyframe-card", "movie-keyframe:" + first]),
            ("voices", ["movie-voice-engine", "movie-make-voices", "movie-approve-voices"]),
            ("video", ["movie-make-clips", "movie-video-engine", "movie-clip-mode", "movie-approve-clips", "movie-clip:" + first]),
            ("sound", ["movie-make-music", "movie-approve-sound", "movie-effects:" + first]),
            ("edit", ["movie-edit-player", "movie-timeline", "movie-export"]),
        ]
        for (stage, names) in pages {
            r = await run("movie.stage", ["stage": .string(stage)])
            check(r?["movie"]["stage"].string == stage && !(r?["movie"]["page"]["title"].string ?? "").isEmpty,
                  "the \(stage) page is in front: \(r?["movie"]["page"]["title"].string ?? "")")
            check(await anchored(names), "and its anchors: \(names.filter { MGTestAnchors.frame($0) == nil })")
        }

        // The Studio agent's pointer goes to a card below the fold: its page scrolls it into view.
        _ = await run("movie.stage", ["stage": "shots"])
        _ = await anchored(["movie-shot:" + first])
        let main = MGTestAnchors.frame("movie-view")
        func shown(_ name: String) -> Bool {
            guard let f = MGTestAnchors.frame(name), let main else { return false }
            return f.midY > main.minY && f.midY < main.maxY
        }
        let wasShown = shown("movie-shot:" + last)
        (model.studio as? StudioController)?.scrollRequest = ("movie-shot:" + last, UUID())
        var scrolled = false
        for _ in 0..<40 where !scrolled {
            try? await Task.sleep(for: .milliseconds(50))
            scrolled = shown("movie-shot:" + last)
        }
        check(!wasShown && scrolled, "the scroll request brings shot 12's card into view (it was below the fold: \(!wasShown))")
        // A shot card's field writes the shot.
        r = await run("movie.set", ["shots": [["id": .string(first), "framing": "CU", "keyframePrompt": "Mara at the rail"]]])
        check(doc.movie.shots[0].framing == "CU" && doc.movie.shots[0].keyframePrompt == "Mara at the rail",
              "a shot card's fields land in the shot")

        check(!doc.isApproved(.keyframes), "an edit of a shot's keyframe prompt takes back the keyframes' approval")
        // The edit's timeline: with no clip, nothing plays and nothing exports.
        for stage in MovieStage.allCases where stage != .edit { doc.approve(stage) }
        _ = await run("movie.stage", ["stage": "edit"])
        await refuses("movie.play", ["play": true], "invalid_state")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-movie-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        await refuses("movie.export", ["folder": .string(folder.path)], "invalid_state")
        await refuses("movie.timeline", ["move": .string(first), "before": ""], "invalid_state")

        // Move to Trash asks first; Cancel keeps it, Move to Trash deletes it. The question names the movie as the
        // movies' list has it: wait for the title typed above to get there.
        for _ in 0 ..< 40 where movies.movieSummaries.first(where: { $0.id == doc.id })?.title != "Smoke Harbour" {
            try? await Task.sleep(for: .milliseconds(50))
        }
        r = await run("movie.trash", ["id": .string(id)])
        check(r?["trash"].string == "Smoke Harbour", "Move to Trash… asks about the movie (\(r?["trash"].string ?? "nothing"))")
        _ = await run("movie.trash", ["cancel": true])
        check(movies.movieSummaries.contains { $0.id == doc.id }, "Cancel keeps it")
        _ = await run("movie.trash", ["id": .string(id)])
        r = await run("movie.trash", ["confirm": true])
        check(!movies.movieSummaries.contains { $0.id == doc.id } && movies.activeMovie == nil
              && r?["movies"].array?.contains(where: { $0["id"].string == id }) == false,
              "Move to Trash deletes it, and the window's centre goes back")
    }
}
