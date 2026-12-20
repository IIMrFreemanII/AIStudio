import AIStudioAppCore
import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import Foundation
import MetalGraphicsAutomation
import MGDesign

extension SmokeTest {
    /// The character sheets in the window's tree (docs/metalgraphics-migration-plan.md, phase 5.6): File ▸ New
    /// Character Chat… opens the gallery; New Character's creator takes a name, chips and an imported portrait step by
    /// step and creates the character; its card's Edit opens the editor over the gallery, whose fields, sections and
    /// menus save; the training step's cost sheet opens and cancels (nothing runs); the memory sheet learns a fact;
    /// a group chat's cast is picked; Delete asks in the sheet and deletes only when answered. Portraits and voice
    /// samples are made only where they refuse (with no GPU server); `--smoke-characters` makes them on the fake one.
    /// What the check makes is deleted at the end.
    @MainActor
    static func checkCharacterSheets(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard CharactersBridge.current != nil else { return check(false, "the window has a characters bridge") }
        let chars = model.charactersModel
        var made: [UUID] = []
        let chatsBefore = Set(model.chatsModel.chats.map(\.id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-characters-\(UUID().uuidString)")
        defer {
            chars.editingCharacter = nil
            chars.creatingCharacter = nil
            chars.memoryCharacter = nil
            chars.showCharacterGallery = false
            for id in made { chars.deleteCharacter(id) }
            for chat in model.chatsModel.chats where !chatsBefore.contains(chat.id) { model.chatsModel.deleteChat(chat.id) }
            try? FileManager.default.removeItem(at: folder)
        }
        func refuses(_ name: String, _ args: AutomationValue, _ code: String) async {
            do {
                _ = try await commands[name]!(args)
                check(false, "\(name) refuses \(args)")
            } catch let error as AutomationError {
                check(error.code == code, "\(name) refuses \(args) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }

        // The gallery, from the menu.
        var r = await run("characters.gallery", ["open": true])
        check(r?["gallery"]["shown"].bool == true && chars.showCharacterGallery && !model.presenter.isPresenting,
              "File ▸ New Character Chat… opens the gallery in the window's tree, not a SwiftUI sheet")
        r = await run("characters.inspect", .object([:]))
        check((r?["gallery"]["templates"].array?.count ?? 0) == CharacterTemplates.all.count && r?["form"] == .null,
              "the templates are cards; no character is being edited")

        // The creator: a name first, chips, steps, an imported portrait, then Create.
        r = await run("characters.new", .object([:]))
        check(r?["form"]["sheet"].string == "creator" && r?["form"]["over"].string == "gallery", "New Character opens the creator over the gallery")
        await refuses("characters.create", ["step": "next"], "invalid_state")
        let category = CharacterOptions.categories(.basics).first { !CharacterOptions.options($0, gender: "man").isEmpty }
        let option = category.flatMap { CharacterOptions.options($0, gender: "man").first }
        let trait = "\(category?.id ?? "")/\(option?.id ?? "")"
        r = await run("characters.edit", ["name": "Smoke Character", "age": 31, "gender": "man", "traits": .array([.string(trait)])])
        check(r?["form"]["name"].string == "Smoke Character" && r?["form"]["gender"].string == "man"
                && r?["form"]["traits"][category?.id ?? ""].array?.first?.string == option?.id && r?["form"]["canSave"].bool == true,
              "the name, age, gender and a chip reach the copy")
        r = await run("characters.create", ["step": "next"])
        check(r?["form"]["step"].number == 1, "Next goes to Look")
        r = await run("characters.create", ["step": 4])
        check(r?["form"]["next"].string == "Skip", "the photo step with no photo says Skip")
        if chars.gpuServer == nil {
            await refuses("characters.portrait", ["action": "make"], "invalid_state")
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = folder.appendingPathComponent("artwork.png")
        let image = NSImage(size: NSSize(width: 96, height: 128), flipped: false) { rect in
            NSColor.systemTeal.setFill() // design: a stand-in picture for the import
            rect.fill()
            return true
        }
        if let tiff = image.tiffRepresentation, let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? data.write(to: png)
        }
        r = await run("characters.portrait", ["action": "import", "path": .string(png.path)])
        check(r?["alert"]["title"].string == "Import this picture?", "Import Artwork… asks first, in the sheet")
        r = await run("characters.alert", ["button": "Import"])
        check(r?["form"]["portraits"].array?.count == 1 && r?["form"]["portraits"].array?.first?["selected"].bool == true
                && r?["alert"] == .null, "Import copies it in as the chosen portrait")
        r = await run("characters.create", ["step": 5])
        if chars.gpuServer == nil {
            await refuses("characters.voice", ["action": "make"], "invalid_state")
        }
        await refuses("characters.voice", ["action": "use", "name": "nope.wav"], "invalid_state")
        guard let id = r?["form"]["id"].string.flatMap(UUID.init(uuidString:)) else { return check(false, "the creator edits a copy") }
        r = await run("characters.edit", ["save": true])
        made.append(id)
        check(r?["form"] == .null && chars.characters.contains { $0.id == id && $0.name == "Smoke Character" }
                && r?["gallery"]["mine"].array?.contains { $0["id"].string == id.uuidString } == true,
              "Create saves the character: a card of yours")

        // The editor, from the card.
        r = await run("characters.open", ["id": .string(id.uuidString)])
        check(r?["form"]["sheet"].string == "editor" && r?["form"]["title"].string == "Edit Smoke Character" && r?["form"]["deletable"].bool == true,
              "Edit opens the editor on it")
        r = await run("characters.edit", ["backstory": "Made by the smoke check.", "checkIn": 8, "section": "face"])
        check(r?["form"]["backstory"].string == "Made by the smoke check." && r?["form"]["checkIn"].number == 8
                && r?["form"]["lookSections"].array?.first { $0["name"].string == "face" }?["open"].bool == true,
              "a field, the Texts-you-first menu and a look section's fold")
        check(r?["form"]["training"]["state"].string == "ready" && r?["form"]["training"]["canMake"].bool == true,
              "a saved SDXL character with a portrait can make training pictures")
        try? await Task.sleep(for: .milliseconds(300))
        check(MGTestAnchors.frame("training-make") != nil, "Make Training Pictures is on screen (the Studio agent's anchor)")
        r = await run("characters.training", ["action": "pictures"])
        check(r?["gate"]["title"].string?.isEmpty == false && (r?["gate"]["lines"].array?.count ?? 0) > 0,
              "Make Training Pictures shows its cost sheet first")
        r = await run("characters.gate", ["action": "cancel"])
        check(r?["gate"] == .null && r?["form"]["training"]["running"].bool == false, "Cancel closes it; nothing runs")
        await refuses("characters.training", ["action": "train"], "invalid_state")
        await refuses("characters.training", ["action": "toggle", "file": "nope.png"], "invalid_state")
        r = await run("characters.edit", ["save": true])
        check(r?["form"] == .null && chars.character(id)?.backstory == "Made by the smoke check." && chars.character(id)?.checkInHours == 8,
              "Save writes the edits")

        // The memory sheet.
        r = await run("characters.memory", ["id": .string(id.uuidString), "addFact": "Likes smoke tests", "stage": "dating"])
        check(r?["memory"]["facts"].array?.contains { $0["text"].string == "Likes smoke tests" } == true && r?["memory"]["stage"].string == "dating",
              "the memory sheet learns a fact")
        r = await run("characters.memory", ["save": true])
        let memory = chars.characterStore.memory(id)
        check(r?["memory"] == .null && memory.facts.contains { $0.text == "Likes smoke tests" } && memory.relationship.stage == .dating,
              "Save writes their memory")

        // A group chat's cast: a second character from a template.
        guard let template = CharacterTemplates.all.first else { return check(false, "a template") }
        r = await run("characters.new", ["template": .string(template.id.uuidString)])
        if let second = r?["form"]["id"].string.flatMap(UUID.init(uuidString:)) {
            r = await run("characters.edit", ["save": true])
            made.append(second)
            r = await run("characters.group", ["pick": .array([.string(id.uuidString), .string(second.uuidString)])])
            check(r?["gallery"]["picking"].bool == true && r?["gallery"]["picked"].array?.count == 2
                    && r?["gallery"]["startTitle"].string == "Start Group Chat (2)", "New Group Chat ticks two cards")
            r = await run("characters.group", ["cancel": true])
            check(r?["gallery"]["picking"].bool == false, "Cancel leaves the cast")
            r = await run("characters.chat", ["id": .string(second.uuidString)])
            check(r?["gallery"]["shown"].bool == false && model.chatsModel.chats.contains { !chatsBefore.contains($0.id) },
                  "a card's Chat opens their chat and closes the gallery")
        } else {
            check(false, "a template's Use opens the creator")
        }

        // Delete asks in the sheet; Cancel keeps it, Delete deletes it.
        r = await run("characters.delete", ["id": .string(id.uuidString)])
        check(r?["alert"]["title"].string == "Delete “Smoke Character”?" && chars.characters.contains { $0.id == id } && !model.presenter.isPresenting,
              "Delete asks first, in the editor; nothing is deleted yet")
        r = await run("characters.alert", ["button": "Cancel"])
        check(r?["alert"] == .null && chars.characters.contains { $0.id == id }, "Cancel keeps it")
        r = await run("characters.delete", .object([:]))
        r = await run("characters.alert", ["button": "Delete"])
        check(r?["form"] == .null && !chars.characters.contains { $0.id == id }, "Delete deletes it and closes the editor")
        if !chars.characters.contains(where: { $0.id == id }) { made.removeAll { $0 == id } }

        _ = await run("characters.gallery", ["open": true])
        r = await run("characters.gallery", ["open": false])
        check(r?["gallery"]["shown"].bool == false && !chars.showCharacterGallery, "Close closes the gallery")

        for (name, args, code) in [("characters.open", AutomationValue.object(["id": "nope"]), "invalid_argument"),
                                   ("characters.edit", ["name": "x"], "invalid_state"),
                                   ("characters.create", ["step": 1], "invalid_state"),
                                   ("characters.alert", ["button": "OK"], "invalid_state"),
                                   ("characters.gate", ["action": "run"], "invalid_state"),
                                   ("characters.memory", .object([:]), "invalid_state")] {
            await refuses(name, args, code)
        }
    }
}
