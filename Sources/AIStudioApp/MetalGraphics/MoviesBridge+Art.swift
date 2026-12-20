import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The picture stages' pages: Cast and Keyframes (docs/metalgraphics-migration-plan.md, phase 5.7).
extension MoviesBridge {
    // MARK: Cast

    func syncCast(_ doc: MovieDocument) {
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.cast)
        let seen = m.characters.filter { !$0.isNarrator }
        let missing = seen.filter { $0.sheets.isEmpty }.count + m.locations.filter { $0.plates.isEmpty }.count
        let total = seen.count + m.locations.count
        put(ws, \.pageTitle, m.locations.isEmpty ? "Cast" : "Cast & Places")
        put(ws, \.pageSubtitle, "One reference sheet per character, made from their look, and an empty plate of each place. "
            + "Keyframes copy faces, clothes and places from the pictures you choose.")
        put(ws, \.makeSheets, MovieButton(
            missing > 0 ? (missing == total ? "Make Sheets…" : "Make Missing…") : "Retake All…",
            enabled: !doc.isBusy && total > 0,
            help: missing > 0 ? "A sheet for each character and a plate for each place without one (you see the cost first)"
                : "A new take of every sheet and plate; the chosen ones stay until you pick another",
            prominent: missing > 0))
        put(ws, \.approveCast, MovieButton(
            approved ? "Approved" : "Approve Cast",
            enabled: !approved && !doc.isBusy && m.castIsReady,
            help: m.castIsReady ? "Locks the sheets in; keyframes are made from them next" : "Every character needs a chosen sheet first",
            prominent: true))
        self.sync("ws.fastPictures", ws, \.fastPictures, m.fastPictures) { doc.movie.fastPictures = $0 }
        put(ws, \.castEmpty, m.characters.isEmpty)
        put(ws, \.hasPlaces, !m.locations.isEmpty)

        let cast = seen.map { c -> (String, AnyObject) in
            let id = "char:" + c.id
            let item: MovieCharacterItem = self.item(id) { MovieCharacterItem(id: c.id) }
            self.watch(id, item.__observers(named: "*"))
            put(item, \.name, c.name)
            let n = m.shots.filter { $0.characters.contains(c.id) }.count
            put(item, \.detail, n == 1 ? "in 1 shot" : "in \(n) shots")
            put(item, \.makeTitle, c.sheets.isEmpty ? "Make Sheet…" : "Another Take…")
            put(item, \.hasTakes, !c.sheets.isEmpty)
            self.sync(id + ".look", item, \.look, c.look) { v in
                if let i = doc.movie.characters.firstIndex(where: { $0.id == c.id }) { doc.movie.characters[i].look = v }
            }
            self.onChange("look:" + c.id, doc.movie.characters.first { $0.id == c.id }?.look ?? "") {
                if doc.isApproved(.cast), !doc.isBusy { doc.reopen(.cast) }
            }
            let takes = self.takeItems(doc, owner: id, takes: c.sheets, selected: c.selectedSheet, pixels: 600, sound: false)
            self.store.setList(id + ".takes", takes.map(\.0), items: takes)
            return (id, item)
        }
        self.store.setList("cast", cast.map(\.0), items: cast)

        let places = m.locations.map { l -> (String, AnyObject) in
            let id = "place:" + l.id
            let item: MoviePlaceItem = self.item(id) { MoviePlaceItem(id: l.id) }
            self.watch(id, item.__observers(named: "*"))
            put(item, \.name, l.name)
            let n = m.scenes.filter { $0.location == l.id }.count
            put(item, \.detail, n == 1 ? "in 1 scene" : "in \(n) scenes")
            put(item, \.makeTitle, l.plates.isEmpty ? "Make Plate…" : "Another Take…")
            put(item, \.hasTakes, !l.plates.isEmpty)
            self.sync(id + ".look", item, \.look, l.look) { v in
                if let i = doc.movie.locations.firstIndex(where: { $0.id == l.id }) { doc.movie.locations[i].look = v }
            }
            self.onChange("placeLook:" + l.id, doc.movie.locations.first { $0.id == l.id }?.look ?? "") {
                if doc.isApproved(.cast), !doc.isBusy { doc.reopen(.cast) }
            }
            let takes = self.takeItems(doc, owner: id, takes: l.plates, selected: l.selectedPlate, pixels: 480, sound: false)
            self.store.setList(id + ".takes", takes.map(\.0), items: takes)
            return (id, item)
        }
        self.store.setList("places", places.map(\.0), items: places)
    }

    // MARK: Keyframes

    func syncKeyframes(_ doc: MovieDocument) {
        guard let movies else { return }
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.keyframes)
        let shots = doc.scopeShots
        let missing = shots.filter { $0.keyframes.isEmpty }.count
        let done = shots.count - missing
        let ready = m.keyframesAreReady(in: doc.sequence)
        put(ws, \.pageTitle, "Keyframes" + (doc.scopeTitle.map { " · " + $0 } ?? ""))
        put(ws, \.pageSubtitle, "\(done) of \(shots.count) shots have a keyframe. Each is the still its clip starts from.")
        put(ws, \.makeKeyframes, MovieButton(
            missing > 0 ? (done == 0 ? "Make Keyframes…" : "Make Missing Keyframes…") : "Retake All…",
            enabled: !doc.isBusy && !shots.isEmpty,
            help: missing > 0 ? "One keyframe for each shot without one (you see the cost first)"
                : "A new take for every shot; the chosen ones stay until you pick another",
            prominent: missing > 0))
        put(ws, \.approveKeyframes, MovieButton(
            approved ? "Approved" : "Approve Keyframes",
            enabled: !approved && !doc.isBusy && ready,
            help: ready ? "Locks the keyframes in; the shots are animated from them next" : "Every shot needs a chosen keyframe first",
            prominent: true))
        self.sync("ws.fastPictures", ws, \.fastPictures, m.fastPictures) { doc.movie.fastPictures = $0 }
        let size = m.aspect.keyframeSize
        put(ws, \.keyframeAspect, Float(size.width) / Float(max(size.height, 1)))

        let index = m.shotIndex
        var groups: [(String, AnyObject)] = []
        for scene in doc.scopeScenes {
            let sceneShots = shots.filter { $0.scene == scene.id }
            guard !sceneShots.isEmpty else { continue }
            let gid = "group:" + scene.id
            let group: MovieGroupItem = self.item(gid) { MovieGroupItem(id: gid) }
            put(group, \.heading, scene.heading)
            groups.append((gid, group))
            var cells: [String] = []
            for shot in sceneShots {
                let sid = shot.id.uuidString
                let id = "shot:" + sid
                let item: MovieShotItem = self.item(id) { MovieShotItem(id: sid) }
                self.watch(id, item.__observers(named: "*"))
                put(item, \.number, (index[shot.id] ?? 0) + 1)
                put(item, \.info, [shot.framing, MovieFormat.seconds(shot.duration)].filter { !$0.isEmpty }.joined(separator: " · "))
                put(item, \.retakeHelp, shot.keyframes.isEmpty ? "Make this shot's keyframe (you see the cost first)"
                    : "Another take of this keyframe (you see the cost first)")
                if let file = shot.selectedKeyframeFile {
                    self.picture(movies.movieStore.url(doc.id, relative: file), pixels: 840) { [weak item] image in
                        guard let item, item.image !== image else { return }
                        item.image = image
                        item.hasImage = true
                    }
                } else {
                    put(item, \.hasImage, false)
                }
                put(item, \.keyframeTakes, shot.keyframes.count > 1)
                let refs = MovieArt.references(for: shot, in: m)
                put(item, \.hasRefs, !refs.isEmpty)
                put(item, \.refs, refs.isEmpty ? "From the prompt alone" : "From " + refs.map(\.label).joined(separator: ", "))
                put(item, \.refsHelp, refs.isEmpty ? "No one is in this shot: a plain picture from the prompt"
                    : "Made from these pictures, so faces, clothes and the place carry over")
                self.sync(id + ".keyframePrompt", item, \.keyframePrompt, shot.keyframePrompt) { v in
                    if let i = doc.movie.shots.firstIndex(where: { $0.id == shot.id }) { doc.movie.shots[i].keyframePrompt = v }
                }
                self.onChange("keyframePrompt:" + sid, doc.movie.shots.first { $0.id == shot.id }?.keyframePrompt ?? "") {
                    if let s = doc.movie.shots.first(where: { $0.id == shot.id }),
                       doc.movie.isApproved(.keyframes, in: doc.movie.sequence(of: s)), !doc.isBusy {
                        doc.reopen(.keyframes, shot: shot.id)
                    }
                }
                let owner = "keyframe:" + sid
                let takes = self.takeItems(doc, owner: owner, takes: shot.keyframes, selected: shot.selectedKeyframe, pixels: 216, sound: false)
                self.store.setList(owner + ".takes", takes.map(\.0), items: takes)
                cells.append(id)
            }
            self.store.setList(gid + ".rows", self.gridRows(cells))
        }
        self.store.setList("groups", groups.map(\.0), items: groups)
    }

    // MARK: Their buttons

    func performArt(_ action: MoviesAction, _ doc: MovieDocument) -> Bool? {
        guard let movies else { return nil }
        switch action {
        case .press("makeSheets"):
            let total = doc.movie.characters.filter { !$0.isNarrator }.count + doc.movie.locations.count
            guard doc.stage == .cast, !doc.isBusy, total > 0 else { return false }
            movies.requestSheets(doc)
            return true
        case .press("approveCast"):
            guard doc.stage == .cast, !doc.isApproved(.cast), !doc.isBusy, doc.movie.castIsReady else { return false }
            doc.approve(.cast)
            doc.stage = .keyframes
            return true
        case .press("makeKeyframes"):
            guard doc.stage == .keyframes, !doc.isBusy, !doc.scopeShots.isEmpty else { return false }
            movies.requestKeyframes(doc)
            return true
        case .press("approveKeyframes"):
            guard doc.stage == .keyframes, !doc.isApproved(.keyframes), !doc.isBusy,
                  doc.movie.keyframesAreReady(in: doc.sequence) else { return false }
            doc.approve(.keyframes)
            return true
        case .editTemplate("sheet"):
            movies.editMovieTemplate(MovieArt.TemplateName.sheet, for: doc) {
                MovieArt.textToImageTemplate(name: MovieArt.TemplateName.sheet)
            }
            return true
        case .editTemplate("keyframe"):
            movies.editMovieTemplate(MovieArt.TemplateName.keyframeEdit, for: doc) { MovieArt.editTemplate() }
            return true
        case .makeSheet(let id):
            guard !doc.isBusy, doc.movie.characters.contains(where: { $0.id == id }) else { return false }
            movies.requestSheets(doc, characters: [id])
            return true
        case .makePlate(let id):
            guard !doc.isBusy, doc.movie.locations.contains(where: { $0.id == id }) else { return false }
            movies.requestSheets(doc, locations: [id])
            return true
        case .retakeKeyframe(let id):
            guard !doc.isBusy, let shot = UUID(uuidString: id), doc.movie.shots.contains(where: { $0.id == shot }) else { return false }
            movies.requestKeyframes(doc, shots: [shot])
            return true
        case .viewKeyframes(let id):
            guard let shot = UUID(uuidString: id), doc.movie.shots.contains(where: { $0.id == shot }) else { return false }
            movies.viewKeyframes(doc, shot: shot)
            return true
        default:
            return nil
        }
    }
}
