import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGStudios
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The character sheets' commands (docs/Automation.md ▸ Characters), on the paths their controls take: the gallery,
/// the editor, the creator, the memory sheet, and the alerts and cost sheet shown over them. Portraits, voice samples
/// and training run real (paid) GPU work: their commands start it only as the buttons do, with a GPU server, and
/// training only through its cost sheet's Run.
extension AIStudioAutomation {
    static var charactersCommands: [String: AutomationHost.Command] {
        [
            "characters.inspect": { _ in try charactersInspect() },
            "characters.gallery": { a in
                let model = try ready()
                _ = try characters()
                if a["open"].bool ?? true {
                    // File ▸ New Character Chat…, as the user opens it.
                    if let (menu, index) = menuItem(titled: "New Character Chat…") {
                        NSApp.activate(ignoringOtherApps: true)
                        menu.performActionForItem(at: index)
                    } else {
                        model.showCharacterGallery = true
                    }
                } else {
                    try did(model.showCharacterGallery, "The gallery is closed.")
                    try characters().perform(.closeGallery)
                }
                return try await charactersSettled()
            },
            "characters.new": { a in
                let bridge = try characters()
                if let template = a["template"].string {
                    // A template card's Use.
                    try did(bridge.perform(.useTemplate(template)), "No template \(template) (characters.inspect lists them).")
                } else {
                    // The gallery's New Character.
                    bridge.perform(.newCharacter)
                }
                return try await charactersSettled()
            },
            "characters.open": { a in
                let bridge = try characters()
                // A card's Edit.
                try did(bridge.perform(.edit(try characterID(a))), "No character with that id.")
                return try await charactersSettled()
            },
            "characters.chat": { a in
                let bridge = try characters()
                // A card's Chat: their chat opens and the gallery closes.
                try did(bridge.perform(.chat(try characterID(a))), "No character with that id.")
                return try await charactersSettled()
            },
            "characters.group": { a in
                let bridge = try characters()
                if a["cancel"].bool == true {
                    try did(bridge.perform(.cancelPicking), "No cast is being chosen.")
                    return try await charactersSettled()
                }
                // New Group Chat, then a click on each card.
                if bridge.picks == nil { try did(bridge.perform(.startPicking), "A group chat needs two characters or more.") }
                for id in a["pick"].array ?? [] {
                    guard let id = id.string else { continue }
                    try did(bridge.perform(.togglePick(id)), "\(id) can't be ticked: not yours, or four are ticked.")
                }
                if a["start"].bool == true {
                    try did(bridge.perform(.startGroup), "Tick two to four characters first.")
                }
                return try await charactersSettled()
            },
            "characters.edit": { a in
                let bridge = try characters()
                try did(bridge.mode != nil, "Neither the editor nor the creator is open (characters.open, characters.new).")
                let f = CharactersStore.shared.form
                // Written to the form as its fields, steppers, sliders, pickers and switches write it.
                if let v = a["name"].string { f.name = v }
                if let v = a["age"].number { f.age = Int(v) }
                if let v = a["gender"].string {
                    if bridge.mode == .creator {
                        try did(["woman", "man", "non-binary"].contains(v), "The creator's gender is woman, man or non-binary.")
                        f.genderChoice = v
                    } else {
                        f.gender = v
                    }
                }
                if let v = a["backstory"].string { f.backstory = v }
                if let v = a["greeting"].string { f.greeting = v }
                if let v = a["look"].string { f.look = v }
                if let v = a["personality"].string { f.personality = v }
                if let v = a["speakingStyle"].string { f.speakingStyle = v }
                if let v = a["likes"].string { f.likes = v }
                if let v = a["voice"].string { f.voice = v }
                if let v = a["voiceEngine"].string {
                    try did(["qwen3-tts", "breeze-tts"].contains(v), "voiceEngine is qwen3-tts or breeze-tts.")
                    f.voiceEngine = v
                }
                if let v = a["temperature"].number { f.temperature = min(max(v, 0.3), 1.5) }
                if let v = a["topP"].number { f.topP = min(max(v, 0.5), 1) }
                if let v = a["initiative"].number { f.initiative = Int(v) }
                if let sends = a["sends"].array?.compactMap(\.string) {
                    f.sendsPhotos = sends.contains("photo")
                    f.sendsVideos = sends.contains("video")
                    f.sendsVoice = sends.contains("voice")
                    f.sendsTalk = sends.contains("talk")
                }
                if let v = a["fastPhotos"].bool { f.fastPhotos = v }
                if let v = a["videoSpeed"].string {
                    try did(["fastest", "fast", "quality"].contains(v), "videoSpeed is fastest, fast or quality.")
                    f.videoSpeed = v
                }
                if let v = a["style"].string {
                    try did(["photoreal", "anime"].contains(v), "style is photoreal or anime.")
                    f.style = v
                }
                if let v = a["family"].string {
                    try did(["sdxl", "chroma", "minimax"].contains(v), "family is sdxl, chroma or minimax.")
                    f.family = v
                }
                if let v = a["adult"].bool { f.adult = v }
                if let v = a["autoUSD"].number { f.autoUSD = min(max(v, 0.01), 0.5) }
                bridge.fieldsChanged()
                // The chips, the look's sections and the menus.
                for t in a["traits"].array?.compactMap(\.string) ?? [] {
                    try did(bridge.perform(.toggleTrait(t)), "No option \(t) (category/option, as characters.inspect's traits).")
                }
                if let section = a["section"].string {
                    try did(bridge.perform(.toggleSection(section)), "No look section \(section) (hair, face, body, style).")
                }
                if let hours = a["checkIn"].number {
                    try did(bridge.perform(.setCheckIn(Int(hours))), "checkIn is 0, 4, 8 or 24 hours.")
                }
                if let v = a["variant"].string {
                    try did(bridge.perform(.setVariant(v)), "No model \(v) for this family (\"\" is the base model).")
                }
                if a["addLoRA"].bool == true { try did(bridge.perform(.addLoRA), "No LoRA of this family in the Models library, or four already.") }
                if let i = a["removeLoRA"].number { try did(bridge.perform(.removeLoRA(Int(i))), "No LoRA row \(Int(i)).") }
                // Save (Create in the creator), or Save & Chat with "chat"; Cancel.
                if a["save"].bool == true || a["save"].string == "chat" {
                    try did(bridge.perform(.save(chat: a["save"].string == "chat")), "It doesn't save: \(CharactersStore.shared.form.problems)")
                } else if a["cancel"].bool == true {
                    bridge.perform(.cancelEdit)
                }
                return try await charactersSettled()
            },
            "characters.create": { a in
                let bridge = try characters()
                try did(bridge.mode == .creator, "The creator is not open (characters.new).")
                if a["surprise"].bool == true { try did(bridge.perform(.surprise), "Surprise Me waits while details are written.") }
                if a["write"].bool == true { try did(bridge.perform(.writeDetails), "Write Details needs a chat model on your GPU server.") }
                if a["stop"].bool == true { try did(bridge.perform(.stopWriting), "Nothing is being written.") }
                if let step = a["step"].number {
                    try did(bridge.perform(.step(Int(step))), "Step \(Int(step)) can't be reached: give them a name first.")
                } else if let step = a["step"].string {
                    switch step {
                    case "next": try did(bridge.perform(.next), "Next waits for a name, and the last step has none.")
                    case "back": try did(bridge.perform(.back), "The first step has no Back.")
                    default: throw AutomationError("invalid_argument", "step is a number (0 to 5), next or back.")
                    }
                }
                return try await charactersSettled()
            },
            "characters.portrait": { a in
                let bridge = try characters()
                try did(bridge.mode != nil, "Neither the editor nor the creator is open.")
                switch a["action"].string ?? "" {
                // Make 4 Photos: four portraits on the GPU server (paid). It refuses without a server.
                case "make": try did(bridge.perform(.makePortraits), "Portraits need a GPU server, and none running already.")
                case "cancel": try did(bridge.perform(.cancelPortraits), "No portraits are being made.")
                case "import":
                    // What Import Artwork… does with the picture chosen: it asks first (characters.alert).
                    guard let path = a["path"].string else { throw AutomationError("invalid_argument", "import needs path.") }
                    try did(bridge.importArtwork(URL(fileURLWithPath: path)), "No picture at \(path), or portraits are being made.")
                case "select":
                    try did(bridge.perform(.selectPortrait(a["name"].string ?? "")), "No portrait with that name.")
                case "delete":
                    try did(bridge.perform(.deletePortrait(a["name"].string ?? "")), "No portrait with that name.")
                default: throw AutomationError("invalid_argument", "action is make, cancel, import, select or delete.")
                }
                return try await charactersSettled()
            },
            "characters.voice": { a in
                let bridge = try characters()
                try did(bridge.mode != nil, "Neither the editor nor the creator is open.")
                switch a["action"].string ?? "" {
                // Make a Voice Sample: designed on the GPU server (paid). It refuses without a server.
                case "make": try did(bridge.perform(.makeVoiceSample), "A voice sample needs a GPU server, and none being made.")
                case "use": try did(bridge.perform(.useVoiceSample(a["name"].string ?? "")), "No voice sample with that name.")
                case "delete": try did(bridge.perform(.deleteVoiceSample(a["name"].string ?? "")), "No voice sample with that name.")
                default: throw AutomationError("invalid_argument", "action is make, use or delete.")
                }
                return try await charactersSettled()
            },
            "characters.training": { a in
                let bridge = try characters()
                try did(bridge.mode == .editor, "The editor is not open.")
                let why = "Training is for saved SDXL and MiniMax characters with a profile photo (characters.inspect says which)."
                switch a["action"].string ?? "" {
                // Each paid step shows its cost sheet first; nothing runs until characters.gate's run.
                case "pictures": try did(bridge.perform(.makeTrainingPictures), why)
                case "train": try did(bridge.perform(.trainLoRA), "Pick 15–30 pictures first. " + why)
                case "redraw": try did(bridge.perform(.redrawTrainingPicture(a["file"].string ?? "")), "No training picture with that file.")
                case "toggle": try did(bridge.perform(.toggleTrainingPicture(a["file"].string ?? "")), "No training picture with that file.")
                case "cancel": try did(bridge.perform(.cancelTraining), "No training step is running.")
                default: throw AutomationError("invalid_argument", "action is pictures, train, redraw, toggle or cancel.")
                }
                return try await charactersSettled()
            },
            "characters.gate": { a in
                let bridge = try characters()
                try did(bridge.gateOpen, "No training cost sheet is open (characters.training).")
                let g = CharactersStore.shared.gate.gate
                switch a["action"].string ?? "" {
                case "choose":
                    guard let p = a["parallel"].number.map(Int.init), g.plans.contains(where: { $0.parallel == p }) else {
                        throw AutomationError("invalid_argument", "choose needs parallel, one of the plans'.")
                    }
                    // A click on the plan.
                    g.chosen = p
                    bridge.fieldsChanged()
                case "run": try did(bridge.perform(.runGate), "No cost sheet is open.")
                case "cancel": try did(bridge.perform(.cancelGate), "No cost sheet is open.")
                default: throw AutomationError("invalid_argument", "action is choose, run or cancel.")
                }
                return try await charactersSettled()
            },
            "characters.memory": { a in
                let bridge = try characters()
                let model = try ready()
                if let s = a["id"].string {
                    guard let id = UUID(uuidString: s), model.charactersModel.character(id) != nil else {
                        throw AutomationError("not_found", "No character with that id.")
                    }
                    // A character chat's header menu ▸ Memory….
                    model.memoryCharacter = CharacterRef(id: id)
                    try await Task.sleep(for: .milliseconds(80))
                }
                try did(bridge.memoryID != nil, "The memory sheet is not open (pass id).")
                let m = CharactersStore.shared.memory
                if let v = a["stage"].string {
                    try did(["strangers", "flirting", "dating", "partners"].contains(v), "stage is strangers, flirting, dating or partners.")
                    m.stage = v
                }
                if let v = a["affection"].number { m.affection = min(max(v, 0), 100) }
                if let v = a["mood"].string { m.mood = v }
                if let v = a["summary"].string { m.summary = v }
                bridge.fieldsChanged()
                if let fact = a["addFact"].string {
                    m.newFact = fact
                    try did(bridge.perform(.addFact), "addFact needs some text.")
                }
                if let id = a["forget"].string { try did(bridge.perform(.forgetFact(id)), "No fact with that id.") }
                if a["save"].bool == true { try did(bridge.perform(.saveMemory), "The memory sheet is not open.") }
                else if a["cancel"].bool == true { try did(bridge.perform(.cancelMemory), "The memory sheet is not open.") }
                return try await charactersSettled()
            },
            "characters.delete": { a in
                let bridge = try characters()
                if a["id"].string != nil, bridge.draft.id.uuidString != a["id"].string || bridge.mode != .editor {
                    try did(bridge.perform(.edit(try characterID(a))), "No character with that id.")
                    try await Task.sleep(for: .milliseconds(80))
                }
                // The editor's Delete: it asks first (characters.alert); nothing is deleted until it is answered.
                try did(bridge.perform(.delete), "The editor is not open on a saved character.")
                return try await charactersSettled()
            },
            "characters.alert": { a in
                let bridge = try characters()
                guard let alert = bridge.pendingAlert else { throw AutomationError("invalid_state", "No alert is up in a character sheet.") }
                guard let label = a["button"].string, let i = alert.buttons.firstIndex(of: label) else {
                    throw AutomationError("invalid_argument", "button is one of: \(alert.buttons.joined(separator: ", ")).")
                }
                // A click on the alert's button.
                bridge.perform(.answerAlert(i))
                return try await charactersSettled()
            },
        ]
    }

    private static func characters() throws -> CharactersBridge {
        guard let bridge = CharactersBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func characterID(_ a: AutomationValue) throws -> String {
        guard let s = a["id"].string, UUID(uuidString: s) != nil else {
            throw AutomationError("invalid_argument", "This command needs id, a character's id from characters.inspect.")
        }
        return s
    }

    private static func charactersSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try charactersInspect()
    }

    static func charactersInspect() throws -> AutomationValue {
        let bridge = try characters()
        let model = try ready()
        let chars = model.charactersModel
        let store = CharactersStore.shared
        let s = store.sheets, f = store.form
        func cards(_ list: String) -> [AutomationValue] {
            store.ids(list).flatMap { CharacterCellRow.cells(of: $0) }.compactMap { id -> AutomationValue? in
                guard let c: CharacterCardItem = store.item(id) else { return nil }
                return ["id": .string(String(id.drop { $0 != ":" }.dropFirst())), "name": .string(c.name), "detail": .string(c.detail),
                        "picked": .bool(c.picked), "hasPhoto": .bool(c.avatar.hasPhoto)]
            }
        }
        var out: [String: AutomationValue] = [
            "gallery": [
                "shown": .bool(s.galleryShown), "picking": .bool(s.picking),
                "picked": .array((bridge.picks ?? []).map { .string($0.uuidString) }), "startTitle": .string(s.startTitle),
                "canGroup": .bool(s.canGroup), "mine": .array(cards("mine")), "templates": .array(cards("templates")),
            ],
            "saved": .array(chars.characters.map { ["id": .string($0.id.uuidString), "name": .string($0.name)] }),
            "form": .null, "memory": .null, "alert": .null, "gate": .null,
        ]
        if let mode = bridge.mode {
            let c = bridge.draft
            var traits: [String: AutomationValue] = [:]
            for (k, v) in c.traits { traits[k] = .array(v.map(AutomationValue.string)) }
            out["form"] = [
                "sheet": .string(mode == .editor ? "editor" : "creator"),
                "over": .string(s.editorInGallery || s.creatorInGallery ? "gallery" : "window"),
                "id": .string(c.id.uuidString), "isNew": .bool(bridge.isNew), "title": .string(f.title),
                "name": .string(c.name), "age": .number(Double(c.age)), "gender": .string(c.gender),
                "backstory": .string(c.backstory), "greeting": .string(c.greeting), "voice": .string(c.voice),
                "traits": .object(traits), "family": .string(c.artModel.family.rawValue), "style": .string(c.artModel.style.rawValue),
                "variant": c.artModel.variant.map(AutomationValue.string) ?? .null,
                "loras": .array(c.loras.map { ["lora": .string($0.lora), "strength": .number($0.strength)] }),
                "checkIn": .number(Double(c.checkInHours)), "temperature": .number(c.temperature),
                "sends": .array(c.media.map { .string($0.rawValue) }), "videoSpeed": .string(c.videoSpeed.rawValue),
                "problems": .string(f.problems), "canSave": .bool(f.canSave), "deletable": .bool(f.deletable),
                "step": .number(Double(f.step)), "stepTitle": .string(f.stepTitle), "next": .string(f.nextTitle),
                "writeNote": .string(f.writeNote), "canWrite": .bool(f.canWrite), "writing": .bool(f.writing),
                "portraits": .array(c.portraits.map { ["name": .string($0), "selected": .bool($0 == c.selectedPortrait)] }),
                "photos": ["canMake": .bool(f.canMakePhotos), "help": .string(f.makePhotosHelp), "running": .bool(f.photosRunning),
                           "problem": .string(f.photosProblem), "footer": .string(f.photosFooter)],
                "voiceSamples": .array(c.voiceSamples.map { ["name": .string($0), "chosen": .bool($0 == c.selectedVoiceSample)] }),
                "voiceSample": ["canMake": .bool(f.canMakeVoice), "help": .string(f.makeVoiceHelp), "running": .bool(f.voiceRunning),
                                "footer": .string(f.voiceFooter)],
                "training": ["state": .string(f.trainingState), "canMake": .bool(f.canMakePictures), "makeHelp": .string(f.makePicturesHelp),
                             "canTrain": .bool(f.canTrain), "running": .bool(f.trainingRunning), "summary": .string(f.trainingSummary)],
                "lookSections": .array(store.ids("traits:look").filter { $0.hasPrefix("section:") }.compactMap { id -> AutomationValue? in
                    guard let e: TraitEntryItem = store.item(id) else { return nil }
                    return ["name": .string(String(id.dropFirst(8))), "open": .bool(e.open), "picked": .string(e.detail)]
                }),
            ]
        }
        if let id = bridge.memoryID {
            let m = bridge.memoryDraft
            out["memory"] = [
                "id": .string(id.uuidString), "title": .string(store.memory.title), "stage": .string(m.relationship.stage.rawValue),
                "affection": .number(Double(m.relationship.affection)), "mood": .string(m.relationship.mood),
                "facts": .array(m.facts.map { ["id": .string("fact:" + $0.id.uuidString), "text": .string($0.text)] }),
                "album": .number(Double(m.album.count)), "summary": .string(m.summary),
            ]
        }
        if let alert = bridge.pendingAlert {
            out["alert"] = ["title": .string(alert.title), "message": .string(alert.message), "buttons": .array(alert.buttons.map(AutomationValue.string))]
        }
        if bridge.gateOpen {
            let g = store.gate.gate
            out["gate"] = [
                "title": .string(g.title), "run": .string(g.runTitle), "total": .string(g.totalCost), "chosen": .number(Double(g.chosen)),
                "plans": .array(g.plans.map { .number(Double($0.parallel)) }),
                "lines": .array(g.lines.map { ["label": .string($0.label), "count": .string($0.count), "cost": .string($0.cost)] }),
            ]
        }
        return .object(out)
    }
}
