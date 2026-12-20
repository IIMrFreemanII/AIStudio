import CharacterCore
import Foundation
import GraphRuntime
import MovieCore
import NodesRemote
import NodesStandard
import Characters

/// What the Prompt Builder has picked: the model to write for, the subject (a person, with the character creator's
/// look options, or anything typed), what happens, and the catalog's chips. `written` turns it into that model's
/// prompt (PromptWriter; docs/prompting.md has the rules).
package struct PromptBuilderDraft: Codable, Equatable {
    package var model: PromptModel = .sdxl
    /// Free text: the whole subject, or for a person what they are ("a lighthouse keeper").
    package var subject = ""
    package var isPerson = true
    package var gender = "woman"
    package var age = 28
    /// The character creator's look picks (category id → option ids).
    package var traits: [String: [String]] = [:]
    package var action = ""
    package var place = ""
    package var text = ""
    package var avoid = ""
    /// For MiniMax: <Picture 1> is the person's face.
    package var faceReference = false
    package var triggerWords = ""
    /// LoRAs from the Models library that fit the model (up to `PromptPreview.maxLoRAs`): their trigger words join the
    /// prompt, the preview draws with them, and Use in Node wires them into the node.
    package var loras: [PromptBuilderLoRA] = []
    /// Catalog picks (group id → choice ids).
    package var picks: [String: [String]] = [:]

    // The preview (PromptBuilderPreview).
    /// The saved character the look came from ("Start from Character"): the preview uses their face, LoRAs and
    /// fine-tune. Changing the draft never changes the character.
    package var characterID: UUID?
    package var characterName = ""
    /// The library fine-tune the preview draws with ("" = the base model).
    package var variant = ""
    package var aspect: PromptPreview.Aspect = .portrait
    package var seed = Int.random(in: 0..<Int(Int32.max))
    /// The same seed for every preview, so a changed option shows only its own effect.
    package var keepSeed = true
    /// Chroma, SD 3.5 and Qwen-Image previews in their fast modes even with a negative, which they then ignore
    /// (`PromptPreview.runsFast`); off: in full whenever there is a negative.
    package var fast = false

    package static let storageKey = "promptBuilder.draft"

    package init() {}

    /// Missing keys (a draft saved by an older build) keep their defaults.
    package init(from decoder: Decoder) throws {
        let k = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? k.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        model = v(.model, model)
        subject = v(.subject, subject)
        isPerson = v(.isPerson, isPerson)
        gender = v(.gender, gender)
        age = v(.age, age)
        traits = v(.traits, traits)
        action = v(.action, action)
        place = v(.place, place)
        text = v(.text, text)
        avoid = v(.avoid, avoid)
        faceReference = v(.faceReference, faceReference)
        triggerWords = v(.triggerWords, triggerWords)
        loras = v(.loras, loras)
        picks = v(.picks, picks)
        characterID = try? k.decodeIfPresent(UUID.self, forKey: .characterID)
        characterName = v(.characterName, characterName)
        variant = v(.variant, variant)
        aspect = v(.aspect, aspect)
        seed = v(.seed, seed)
        keepSeed = v(.keepSeed, keepSeed)
        fast = v(.fast, fast)
    }

    /// Takes a saved character's look, age, gender, image model and trigger words (`model`/`triggerWords` from
    /// `CharacterArt.promptModel` and `AppModel.artContext`). The scene, picks and Keep-out text stay.
    package mutating func apply(character c: CharacterCore.Character, model: PromptModel, triggerWords words: [String]) {
        characterID = c.id
        characterName = c.name
        isPerson = true
        gender = c.gender.isEmpty ? "person" : c.gender
        age = max(c.age, AgeGuard.minimumAge)
        traits = c.traits
        subject = Self.clean(c.look)
        self.model = model
        variant = c.artModel.variant ?? ""
        triggerWords = words.joined(separator: ", ")
        // MiniMax keeps the face from <Picture 1>, which the preview fills with the character's face.
        faceReference = model == .minimaxImage
        if picks["medium"] == nil {
            picks["medium"] = [c.artModel.style == .anime ? "anime" : "candid-phone"]
        }
    }

    /// What differs from `old`, in words ("+ Freckles", "− Golden hour", "Seed 12 → 40"): under two previews compared.
    package func changes(from old: PromptBuilderDraft) -> [String] {
        var out: [String] = []
        func field(_ name: String, _ a: String, _ b: String) {
            if a != b { out.append(b.isEmpty ? "− \(name)" : "\(name): \(b)") }
        }
        if model != old.model { out.append("Model: \(model.title)") }
        field("Subject", old.subject, subject)
        if gender != old.gender { out.append("Gender: \(gender)") }
        if age != old.age { out.append("Age \(old.age) → \(age)") }
        func labels(_ ids: Set<String>, _ label: (String) -> String?) -> [String] { ids.compactMap(label).sorted() }
        for id in Set(traits.keys).union(old.traits.keys).sorted() {
            let a = Set(old.traits[id] ?? []), b = Set(traits[id] ?? [])
            let cat = CharacterOptions.category(id)
            let label: (String) -> String? = { o in cat?.options.first { $0.id == o }?.label ?? o }
            out += labels(b.subtracting(a), label).map { "+ \($0)" }
            out += labels(a.subtracting(b), label).map { "− \($0)" }
        }
        for id in Set(picks.keys).union(old.picks.keys).sorted() {
            let a = Set(old.picks[id] ?? []), b = Set(picks[id] ?? [])
            let group = PromptCatalog.group(id)
            let label: (String) -> String? = { c in group?.choices.first { $0.id == c }?.label ?? c }
            out += labels(b.subtracting(a), label).map { "+ \($0)" }
            out += labels(a.subtracting(b), label).map { "− \($0)" }
        }
        field("Action", old.action, action)
        field("Place", old.place, place)
        field("Text", old.text, text)
        field("Keep out", old.avoid, avoid)
        field("Trigger words", old.triggerWords, triggerWords)
        if variant != old.variant { out.append(variant.isEmpty ? "Base model" : "Fine-tune changed") }
        if aspect != old.aspect { out.append(aspect.title) }
        if seed != old.seed { out.append("Seed \(old.seed) → \(seed)") }
        return out
    }

    /// Unlinks the character (the look picks stay).
    package mutating func detachCharacter() {
        characterID = nil
        characterName = ""
    }

    /// The description the writers read.
    var spec: PromptSpec {
        var s = PromptSpec()
        let who = Self.clean(subject)
        if isPerson {
            let g = Self.clean(gender)
            s.subject = "a \(max(age, AgeGuard.minimumAge))-year-old adult " + (g.isEmpty ? "person" : g)
                + (who.isEmpty ? "" : ", \(who)")
            switch g.lowercased() {
            case "woman": s.pronoun = .she
            case "man": s.pronoun = .he
            default: s.pronoun = .they
            }
            s.coverage = PromptCatalog.coverage(picks, adult: adult)
            let parts = CharacterOptions.lookParts(traits, gender: g, coverage: s.coverage, adult: adult,
                                                   booru: model.readsBooru)
            s.details = parts.details
            s.body = parts.body
            s.outfit = parts.outfit
            s.avoid = AgeGuard.negative.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } + parts.avoid
            s.without = parts.without
            if faceReference { s.reference = .faceAndHair }
        } else {
            s.subject = who
            s.pronoun = .it
        }
        s.action = Self.clean(action)
        s.place = Self.clean(place)
        s.text = Self.clean(text)
        s.avoid += Self.list(avoid)
        var words: [String] = []
        for w in Self.list(triggerWords) + loras.flatMap(\.triggerWords) where !words.contains(w) { words.append(w) }
        s.triggerWords = words
        PromptCatalog.apply(picks, to: &s, model: model, adult: adult && isPerson)
        return s
    }

    /// The 18+ options are on ("Show 18+ options"; automated runs set `adultOverride` instead of the user default).
    var adult: Bool { CharactersModel.adultOptions }
    nonisolated static var adultOverride: Bool? {
        get { CharactersModel.adultOverride }
        set { CharactersModel.adultOverride = newValue }
    }

    /// The prompt for the picked model; nil when a free-text field describes someone under 18.
    package var written: WrittenPrompt? {
        if problem != nil { return nil }
        return PromptWriter.write(spec, for: model)
    }

    /// Why nothing can be written (a youth term in the text), else nil.
    package var problem: String? {
        for (field, value) in [("Subject", subject), ("What happens", action), ("Place", place), ("Text", text)] {
            if let term = AgeGuard.youthTerm(in: value) { return "\(field) describes someone under 18 (“\(term)”)." }
        }
        return nil
    }

    private static func clean(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,.;"))
    }

    private static func list(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The library family whose LoRAs fit `model` in the builder window (nil: it takes none). In a node's sheet the
    /// node's own family is used (`PromptBuilderTarget.loraFamily`).
    package static func loraFamily(_ model: PromptModel) -> String? {
        switch model {
        case .wan: "wan-2.2-t2v"  // LibraryEntry.fits counts every Wan 2.2 LoRA
        case .ltx23: "ltx-2.3"
        case .minimaxVideo: "minimax-h3"
        default: PromptPreview.nodeType(model).flatMap { RemoteNodes.libraryFamilies[$0] }
        }
    }

    /// Drops the LoRAs that don't fit `family` (the model changed); nil family: all of them.
    @MainActor package mutating func keepLoRAs(fitting family: String?, library: (any CharacterLoRALibrary)?) {
        guard let family else { loras = []; return }
        loras.removeAll { l in
            guard let f = library?.item(l.id)?.family else { return false }  // unknown family: fits everything
            return !LibraryEntry.fits(f, family)
        }
    }

    /// The prompt model of a node type (and, for SDXL, its fine-tune's Civitai base model); nil when the node takes no
    /// prompt the builder can write.
    package static func promptModel(nodeType: String, baseModel: String?) -> PromptModel? {
        switch nodeType {
        case "RemoteSDXL": PromptModel.sdxl(baseModel: baseModel)
        case "RemoteSD35": .sd35
        case "RemoteFlux": .flux
        case "RemoteChroma": .chroma
        case "RemoteAnima": .anima
        case "RemoteQwenImage", "RemoteQwenImageEdit": .qwenImage
        case "RemoteH3Image": .minimaxImage
        case "RemoteWanTextToVideo", "RemoteWanImageToVideo", "RemoteWanSpeechToVideo": .wan
        case "RemoteLTX23": .ltx23
        case "RemoteH3Video", "RemoteH3References": .minimaxVideo
        default: nil
        }
    }
}

/// The node the Prompt Builder sheet writes into.
package struct PromptBuilderTarget: Identifiable, Equatable {
    package let id: String  // node id
    package let model: PromptModel
    /// The node has a negative prompt input.
    package let takesNegative: Bool
    /// The library family of the node's LoRAs (nil: it takes none).
    package var loraFamily: String? = nil

    package init(id: String, model: PromptModel, takesNegative: Bool, loraFamily: String? = nil) {
        self.id = id; self.model = model; self.takesNegative = takesNegative; self.loraFamily = loraFamily
    }
}

extension PromptBuilderDraft {
    /// Chains `loras` into node `id`'s `loras` input as `RemoteLoRA` nodes, ahead of the ones already wired there. A
    /// LoRA already in that chain isn't added twice (Use in Node pressed again), and the chain stays within the
    /// node's limit (`RemoteNodes.maxFluxLoRAs`). Returns how many were added.
    @discardableResult
    package static func wireLoRAs(_ loras: [PromptBuilderLoRA], into id: String, graph g: inout Graph) -> Int {
        guard let t = g.nodes.firstIndex(where: { $0.id == id }) else { return 0 }
        // The LoRAs already wired: follow the chain upstream.
        var wired: [String] = []
        var link = g.nodes[t].inputs["loras"]
        var seen = Set<String>()
        while case .link(let up, _)? = link, seen.insert(up).inserted, let n = g[up], n.type == "RemoteLoRA" {
            if case .value(.string(let lib))? = n.inputs["lora"] { wired.append(lib) }
            link = n.inputs["loras"]
        }
        let room = max(RemoteNodes.maxFluxLoRAs - seen.count, 0)
        let new = Array(loras.filter { !$0.id.isEmpty && !wired.contains($0.id) }.prefix(room))
        guard !new.isEmpty else { return 0 }
        let p = g.nodes[t].position ?? GraphPoint(x: 640, y: 120)
        var head = g.nodes[t].inputs["loras"]
        for (k, l) in new.enumerated() {
            var n = 1
            while g["lora\(n)"] != nil { n += 1 }
            var inputs: [String: NodeInput] = ["lora": .value(.string(l.id)), "path": .value(.string("")),
                                               "strength": .value(.double(l.strength))]
            if let head { inputs["loras"] = head }
            g.nodes.append(GraphNode(id: "lora\(n)", type: "RemoteLoRA", inputs: inputs,
                                     position: GraphPoint(x: p.x - 320, y: p.y + Double(seen.count + k) * 170)))
            head = .link(node: "lora\(n)", output: "loras")
        }
        g.nodes[t].inputs["loras"] = head
        return new.count
    }
}

/// One LoRA the Prompt Builder uses: a Models library id, its strength, and its trigger words (copied when picked).
package struct PromptBuilderLoRA: Codable, Equatable, Hashable {
    package var id: String
    package var strength = 0.8
    package var triggerWords: [String] = []

    package init(id: String, strength: Double = 0.8, triggerWords: [String] = []) {
        self.id = id; self.strength = strength; self.triggerWords = triggerWords
    }
}

extension PromptBuilderDraft {
    /// A rough CLIP token count: words and punctuation, plus a share for long words split into pieces.
    package static func estimatedTokens(_ s: String) -> Int {
        var n = 0
        for word in s.split(whereSeparator: { $0.isWhitespace }) {
            let letters = word.filter { $0.isLetter || $0.isNumber }.count
            n += max(1, Int((Double(letters) / 6).rounded(.up))) + word.filter { ",.:()".contains($0) }.count
        }
        return n
    }

    /// One line on how the model reads a prompt (docs/prompting.md).
    package static func howItReads(_ m: PromptModel) -> String {
        switch m.dialect {
        case .tags:
            return "Reads a short comma list: the first words weigh most. Picks are weighted (…:1.2)"
                + (m.takesWeights ? "" : " where the model supports it") + "; exclusions go in the negative."
                + (m.qualityTags.isEmpty ? "" : " Adds this family's quality tags.")
        case .sentences:
            return "Reads plain sentences describing what is visible." + (m.takesNegative
                ? " Exclusions go in the negative." : " It has no negative prompt: exclusions are written as sentences.")
        case .narrative:
            return "Reads one detailed paragraph: purpose and framing first, then the subject, then light and colour. "
                + "No negative prompt and no quality words; exclusions are closing sentences, and it is told to draw no text unless you ask for some."
        case .motion:
            return "Reads one flowing paragraph: the shot and camera move, then the action as it unfolds, the look, place and light"
                + (m.hasSound ? ", and what is heard." : ".") + (m.takesNegative ? " Exclusions go in the negative." : "")
        }
    }

    /// The subject field's prompt: who a person is, or what the subject is.
    package var subjectPrompt: String {
        isPerson ? "Who they are (optional): a lighthouse keeper, a jazz singer…"
            : "The subject: a red fox, a vintage motorbike, a misty harbour…"
    }
}
