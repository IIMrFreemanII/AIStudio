import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import Foundation
import MetalGraphicsLib
import MGStudios
import MovieCore
import NodesRemote
import NodesStandard
import Observation
import PromptStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Prompt Builder (`PromptBuilderStore`), on main (docs/metalgraphics-migration-plan.md, phase 5.9). Two of
/// them: the window's (Generate ▸ Prompt Builder…, a MetalGraphics host in its SwiftUI `Window`) and the main
/// window's sheet for one node (`PromptsModel.promptBuilderTarget`, presented by the window's tree). Each keeps a
/// `PromptBuilderDraft`, saved in `AppDefaults` on every change as the SwiftUI builder's `@AppStorage` was; mirrors
/// what it writes and computes into the form; reads back what the fields write; and does what the buttons ask through
/// the models' own calls: Use in Node is one `mutate` undo step, Engine Chat… opens the prompt dock, Refine in Chat a
/// prompt chat.
@MainActor
package final class PromptBuilderBridge {
    /// The window's builder and the sheet's.
    package static var window: PromptBuilderBridge?
    package static var sheet: PromptBuilderBridge?

    private weak var app: AppModel?
    package let store: PromptBuilderStore
    package let inSheet: Bool
    private var form: PromptBuilderFormModel { self.store.form }
    private var lists: CharactersStore { self.store.lists }
    private var watchers: [ModelWatcher] = []
    private var mirroring = false
    private var mirrorPending = false

    // What is open
    /// The window is up, or the sheet.
    private(set) var isOpen = false
    /// The window's draft came from `AppDefaults` once, as the SwiftUI window's `onAppear` read it.
    private var loaded = false
    /// The node the sheet writes into.
    private(set) var target: PromptBuilderTarget?
    private(set) var draft = PromptBuilderDraft()
    /// The look's options are folded until opened; open at first when something is picked.
    private var lookOpen = false
    /// The look sections open; nil until one is folded (Hair and those with picks start open).
    private var openSections: Set<String>?
    private var copied = ""
    /// What the chip lists were laid out for: rebuilt when it changes.
    private var builtLook = ""
    private var builtGroups = ""
    /// The left column's width for the chips' rows, from the tree (in steps, so a resize lays them out again only
    /// now and then).
    private var chipWidth: Double = 520
    private var lookWidths: Set<Int> = []

    // The preview
    private(set) var shots: [PromptPreviewShot] = []
    private var shownShot: UUID?
    private var comparing = false
    private var previewTask: Task<Void, Never>?
    private var status = ""
    private var previewError = ""
    private var spent = 0.0
    private let pictures = PictureCache()

    /// The LoRA rows whose sliders the bridge watches.
    private var watchedLoRAs: Set<ObjectIdentifier> = []
    private var anchorNames: Set<String> = []
    /// The AppKit view the window's tree draws into: its frames become the anchors.
    weak var hostView: NSView?

    package init(model: AppModel, store: PromptBuilderStore, inSheet: Bool) {
        self.app = model
        self.store = store
        self.inSheet = inSheet
        store.form.inSheet = inSheet
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        store.lists.setActions(perform: { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleTrait(let key): _ = self.perform(.toggleTrait(key))
            case .toggleSection(let raw): _ = self.perform(.toggleSection(raw))
            default: break
            }
        })
        for observers in [store.form.__observers(named: "*"), store.lists.form.__observers(named: "*")] {
            let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
            observers.add(watcher, token: 0)
            self.watchers.append(watcher)
        }
        self.mirror()
    }

    /// Both builders, made with the window's model.
    package static func ensure(model: AppModel) {
        if Self.window == nil { Self.window = PromptBuilderBridge(model: model, store: .window, inSheet: false) }
        if Self.sheet == nil { Self.sheet = PromptBuilderBridge(model: model, store: .sheet, inSheet: true) }
    }

    private var prompts: PromptsModel? { self.app?.promptsModel }

    // MARK: Into the builder

    package func mirror() {
        guard let app = self.app else { return }
        let target = withObservationTracking { () -> PromptBuilderTarget? in
            _ = app.promptsModel.characters
            _ = app.promptsModel.gpuServerIDs
            return self.inSheet ? app.promptsModel.promptBuilderTarget : nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write {
            if self.inSheet {
                if let t = target, t != self.target {
                    self.openSheet(t)
                } else if target == nil, self.isOpen {
                    self.closeSheet()
                }
            }
            if self.isOpen { self.refresh() }
        }
        self.updateAnchors()
    }

    /// Nothing waits to be mirrored, and the form shows what the draft writes and holds what its fields wrote: what a
    /// check can read (`promptBuilder.*` wait for it rather than a fixed time).
    package var settled: Bool {
        guard self.isOpen else { return !self.mirrorPending }
        let d = self.draft, f = self.form, written = d.written
        return !self.mirrorPending && f.avoid == d.avoid && f.subject == d.subject
            && f.prompt == (written?.prompt ?? "") && f.negative == (written?.negative ?? "")
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private func write(_ body: () -> Void) {
        let was = self.mirroring
        self.mirroring = true
        body()
        self.mirroring = was
    }

    /// The window opened (its host appeared): the draft as it was left, the previews kept.
    package func windowOpened() {
        guard !self.inSheet else { return }
        if !self.loaded {
            self.loaded = true
            self.draft = Self.storedDraft() ?? self.draft
            self.lookOpen = !self.draft.traits.isEmpty
        }
        self.isOpen = true
        self.begin()
    }

    /// The window closed: a preview running stops, as the SwiftUI panel's did.
    package func windowClosed() {
        guard !self.inSheet else { return }
        self.previewTask?.cancel()
        self.isOpen = false
        self.updateAnchors()
    }

    private func openSheet(_ t: PromptBuilderTarget) {
        self.target = t
        var d = Self.storedDraft() ?? PromptBuilderDraft()
        d.model = t.model
        self.draft = d
        self.lookOpen = !d.traits.isEmpty
        self.openSections = nil
        self.comparing = false
        self.shownShot = nil
        self.previewError = ""
        self.isOpen = true
        put(self.form, \.useTitle, "Use in Node")
        self.begin()
        put(self.form, \.sheetShown, true)
    }

    private func begin() {
        self.write {
            self.draft.keepLoRAs(fitting: self.loraFamily, library: self.library)
            self.shots = self.prompts?.promptPreviews() ?? []
            self.builtLook = ""
            self.builtGroups = ""
            self.save()
            self.refresh()
        }
        self.updateAnchors()
    }

    /// The sheet went (Cancel, Use in Node, Engine Chat…, Escape): the model forgets the node.
    private func closeSheet() {
        self.previewTask?.cancel()
        self.isOpen = false
        self.target = nil
        put(self.form, \.sheetShown, false)
        if self.app?.promptsModel.promptBuilderTarget != nil { self.app?.promptsModel.promptBuilderTarget = nil }
        self.updateAnchors()
    }

    private static func storedDraft() -> PromptBuilderDraft? {
        guard let s = AppDefaults.shared.string(forKey: PromptBuilderDraft.storageKey) else { return nil }
        return try? JSONDecoder().decode(PromptBuilderDraft.self, from: Data(s.utf8))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(self.draft) {
            AppDefaults.shared.set(String(decoding: data, as: UTF8.self), forKey: PromptBuilderDraft.storageKey)
        }
    }

    /// A change to the draft: saved, and shown.
    private func change(_ body: (inout PromptBuilderDraft) -> Void) {
        var d = self.draft
        body(&d)
        guard d != self.draft else { return }
        self.draft = d
        self.save()
        self.refresh()
    }

    // MARK: What it shows

    private var library: (any CharacterLoRALibrary)? { self.prompts?.loraLibrary }
    private var lockedModel: Bool { self.inSheet }
    private var loraFamily: String? { self.inSheet ? self.target?.loraFamily : PromptBuilderDraft.loraFamily(self.draft.model) }
    private var availableLoRAs: [LibraryEntry] { self.loraFamily.map { self.library?.loras(for: $0) ?? [] } ?? [] }
    private var adultSwitch: Bool { AppDefaults.shared.bool(forKey: CharactersModel.adultOptionsKey) }

    private func refresh() {
        guard let prompts = self.prompts else { return }
        let d = self.draft, f = self.form
        let written = d.written

        // Model and subject
        put(f, \.lockedModel, self.lockedModel)
        put(f, \.modelTitle, d.model.title)
        put(f, \.modelChoices, PromptModel.allCases.map { CharacterChoice(id: $0.rawValue, title: $0.title, checked: $0 == d.model) })
        var characters = [CharacterChoice(id: "", title: "No character", checked: d.characterID == nil)]
        characters += prompts.characters.map { CharacterChoice(id: $0.id.uuidString, title: $0.name, checked: $0.id == d.characterID) }
        if let id = d.characterID, !prompts.characters.contains(where: { $0.id == id }) {
            characters.append(CharacterChoice(id: id.uuidString, title: d.characterName.isEmpty ? "Missing character" : "\(d.characterName) (deleted)",
                                              checked: true))
        }
        put(f, \.characterChoices, characters)
        put(f, \.characterTitle, characters.first(where: \.checked)?.title ?? "No character")
        put(f, \.isPerson, d.isPerson)
        put(f, \.gender, d.gender)
        put(f, \.age, d.age)
        put(f, \.minimumAge, AgeGuard.minimumAge)
        put(f, \.subject, d.subject)
        put(f, \.subjectPrompt, d.subjectPrompt)
        put(f, \.takesFaceReference, d.model == .minimaxImage)
        put(f, \.faceReference, d.faceReference)

        self.refreshLoRAs()
        self.refreshLook()

        // What happens and where, the chips, the extras
        put(f, \.action, d.action)
        put(f, \.actionPrompt, d.model.isVideo ? "What happens: she turns, laughs and walks out of frame…"
            : "What they're doing: reading by the window, mid-laugh…")
        put(f, \.place, d.place)
        self.refreshGroups()
        put(f, \.drawsText, d.model.drawsText)
        put(f, \.text, d.text)
        put(f, \.takesTriggerWords, d.model.dialect == .tags || d.model.dialect == .sentences)
        put(f, \.triggerWords, d.triggerWords)
        put(f, \.triggerPrompt, d.loras.isEmpty ? "LoRA trigger words, comma-separated"
            : "More trigger words, comma-separated (the picked LoRAs' are added)")
        put(f, \.avoid, d.avoid)
        put(f, \.avoidPrompt, d.model.takesNegative ? "Keep out (negative prompt), comma-separated"
            : "Keep out (\(d.model.title) has no negative prompt: these become words)")

        // What it writes
        put(f, \.howItReads, PromptBuilderDraft.howItReads(d.model))
        put(f, \.problem, d.problem ?? "")
        put(f, \.prompt, written?.prompt ?? "")
        put(f, \.negative, written?.negative ?? "")
        put(f, \.takesNegative, d.model.takesNegative)
        if d.model.dialect == .tags, let p = written?.prompt, !p.isEmpty {
            let tokens = PromptBuilderDraft.estimatedTokens(p)
            put(f, \.tokensLine, "About \(tokens) tokens" + (tokens > 75 ? ": past CLIP's first 75 the server splits it into chunks, which weigh less" : ""))
            put(f, \.tokensOver, tokens > 75)
        } else {
            put(f, \.tokensLine, "")
            put(f, \.tokensOver, false)
        }
        put(f, \.copied, self.copied)
        put(f, \.canUse, !(written?.prompt ?? "").isEmpty)

        self.refreshPreview()
    }

    private func refreshLoRAs() {
        let f = self.form, d = self.draft
        let family = self.loraFamily
        put(f, \.lorasShown, family != nil)
        guard family != nil else {
            self.lists.setList("loras", [])
            return
        }
        let name = LoRASources.familyName(family)
        let available = self.availableLoRAs
        put(f, \.canAddLoRA, !available.isEmpty && d.loras.count < PromptPreview.maxLoRAs)
        put(f, \.addLoRAHelp, available.isEmpty ? "Add a \(name) LoRA in the Models library first (⇧⌘M)"
            : "Use a \(name) LoRA from the Models library (up to \(PromptPreview.maxLoRAs)): its trigger words join the prompt, and the preview and Use in Node draw with it")
        put(f, \.noLoRAsNote, available.isEmpty ? "No \(name) LoRAs in the Models library yet" : "")
        put(f, \.loraChoices, available.map { CharacterChoice(id: $0.id, title: self.library?.loraTitle($0, for: family ?? "") ?? $0.title) })
        var rows: [(String, AnyObject)] = []
        for (i, l) in d.loras.enumerated() {
            let id = "lora:\(i)"
            let item: BuilderLoRAItem = self.lists.item(id) ?? BuilderLoRAItem(id: id)
            put(item, \.index, i)
            put(item, \.id, id)
            let title = available.first { $0.id == l.id }.map { self.library?.loraTitle($0, for: family ?? "") ?? $0.title }
                ?? (l.id.isEmpty ? "Pick a LoRA" : "Missing: \(l.id)")
            put(item, \.title, title)
            put(item, \.strength, l.strength)
            put(item, \.strengthText, String(format: "%.2f", l.strength))
            put(item, \.adds, l.triggerWords.isEmpty ? "" : "Adds: " + l.triggerWords.joined(separator: ", "))
            put(item, \.help, "A \(name) LoRA from the Models library")
            if self.watchedLoRAs.insert(ObjectIdentifier(item)).inserted {
                let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
                item.__observers(named: "*").add(watcher, token: 0)
                self.watchers.append(watcher)
            }
            rows.append((id, item))
        }
        self.lists.setList("loras", rows.map { $0.0 }, items: rows)
    }

    /// The look's chips (the character creator's), laid out again when the gender, the 18+ switch, a section's fold
    /// or the column's width changes.
    private func refreshLook() {
        let d = self.draft
        let n = d.traits.values.reduce(0) { $0 + $1.count }
        put(self.form, \.lookPicked, n > 0 ? "\(n) picked" : "")
        put(self.form, \.lookOpen, self.lookOpen)
        put(self.lists.form, \.adult, self.adultSwitch)
        guard d.isPerson, self.lookOpen else { return }
        let width = self.chipWidth
        let key = "\(d.gender)|\(self.adultSwitch)|\(Int(width))|\((self.openSections ?? []).sorted())|\(self.openSections == nil)"
            + "|\(self.openSections == nil ? CharacterOptions.Section.allCases.map { "\(self.isOpen($0))" }.joined() : "")"
        if key != self.builtLook {
            self.builtLook = key
            self.lookWidths.insert(Int(width))
            TraitLists(store: self.lists, traits: d.traits, gender: d.gender, adult: self.adultSwitch, width: width,
                       isOpen: { [unowned self] in self.isOpen($0) },
                       picture: { [unowned self] url, set in self.pictures.load(url, pixels: 224, square: false, set) })
                .build(groups: [], look: true)
        }
        TraitLists.refreshPicks(self.lists, traits: d.traits, widths: Array(self.lookWidths))
    }

    private func picks(_ section: CharacterOptions.Section) -> Int {
        CharacterOptions.categories(section).reduce(0) { $0 + (self.draft.traits[$1.id]?.count ?? 0) }
    }

    private func isOpen(_ section: CharacterOptions.Section) -> Bool {
        if let open = self.openSections { return open.contains(section.rawValue) }
        return section == .hair || self.picks(section) > 0
    }

    /// The catalog's chip groups for the model (the place group under its field), and what is picked.
    private func refreshGroups() {
        let d = self.draft
        let adult = self.adultSwitch && d.isPerson
        let width = Int(self.chipWidth)
        let key = "\(d.model.rawValue)|\(adult)|\(width)"
        func chip(_ id: String, group: String, _ c: PromptCatalog.Choice) -> (String, AnyObject) {
            let item: TraitChipItem = self.lists.item(id) ?? TraitChipItem(id: id)
            put(item, \.category, group)
            put(item, \.option, c.id)
            put(item, \.label, c.label)
            return (id, item)
        }
        if key != self.builtGroups {
            self.builtGroups = key
            var entries: [(String, AnyObject)] = []
            for g in PromptCatalog.groups(for: d.model, adult: adult) where g.field != .place {
                let id = "group:\(g.id):\(width)"
                let entry: TraitEntryItem = self.lists.item(id) ?? TraitEntryItem(id: id)
                put(entry, \.title, g.title)
                put(entry, \.detail, g.max > 1 ? "up to \(g.max)" : "")
                let chips = g.choices.map { chip("choice:\(g.id)/\($0.id)", group: g.id, $0) }
                self.lists.setItems(chips)
                entry.chipRows = ChipRows.rows(zip(chips.map { $0.0 }, g.choices.map { ChipRows.chipWidth($0.label) }).map { ($0, $1) },
                                               width: Double(width), spacing: 6)
                entries.append((id, entry))
            }
            self.lists.setList("groups", entries.map { $0.0 }, items: entries)
            if let places = PromptCatalog.group("place") {
                let id = "places:\(width)"
                let entry: TraitEntryItem = self.lists.item(id) ?? TraitEntryItem(id: id)
                let chips = places.choices.map { chip("place:\($0.id)", group: "place", $0) }
                self.lists.setItems(chips)
                entry.chipRows = ChipRows.rows(zip(chips.map { $0.0 }, places.choices.map { ChipRows.chipWidth($0.label) }).map { ($0, $1) },
                                               width: Double(width), spacing: 6)
                self.lists.setList("places", [id], items: [(id, entry)])
            }
        }
        for g in PromptCatalog.groups where g.field != .place {
            let picked = Set(d.picks[g.id] ?? [])
            for c in g.choices {
                guard let item: TraitChipItem = self.lists.item("choice:\(g.id)/\(c.id)") else { continue }
                put(item, \.picked, picked.contains(c.id))
                put(item, \.help, c.words(for: d.model))
            }
        }
        for c in PromptCatalog.group("place")?.choices ?? [] {
            guard let item: TraitChipItem = self.lists.item("place:\(c.id)") else { continue }
            put(item, \.picked, d.place == c.words)
            put(item, \.help, c.words)
        }
    }

    // MARK: The preview

    private var canDraw: Bool { PromptPreview.nodeType(self.draft.model) != nil }
    private var libraryFamily: String? { PromptPreview.nodeType(self.draft.model).flatMap { RemoteNodes.libraryFamilies[$0] } }

    private var currentShot: PromptPreviewShot? { self.shots.first { $0.id == self.shownShot } ?? self.shots.first }

    /// The one before the shown one in the strip (older).
    private var previousShot: PromptPreviewShot? {
        guard let c = self.currentShot, let i = self.shots.firstIndex(of: c), i + 1 < self.shots.count else { return nil }
        return self.shots[i + 1]
    }

    private func shot(_ id: String) -> PromptPreviewShot? {
        if id.isEmpty { return self.currentShot }
        return self.shots.first { $0.id.uuidString == id }
    }

    private func refreshPreview() {
        guard let prompts = self.prompts else { return }
        let f = self.form, d = self.draft
        put(f, \.canDraw, self.canDraw)
        if let c = prompts.previewCharacter(d) {
            put(f, \.previewNote, "Draws \(c.name) with their face, LoRAs and fine-tune.")
        } else if d.characterID != nil {
            put(f, \.previewNote, "\(d.characterName)'s face is only used on their own image model.")
        } else {
            put(f, \.previewNote, "")
        }
        put(f, \.aspect, d.aspect.rawValue)
        put(f, \.keepSeed, d.keepSeed)
        put(f, \.fastShown, PromptPreview.fastModels.contains(d.model) && prompts.previewCharacter(d) == nil)
        put(f, \.fast, d.fast)
        put(f, \.seedHelp, "New seed (\(d.seed))")
        if PromptPreview.takesFineTune(d.model), let family = self.libraryFamily {
            var o = [CharacterChoice(id: "", title: RemoteNodes.baseTitle(family: family))]
            o += (self.library?.models(for: family) ?? []).map { CharacterChoice(id: $0.id, title: $0.title) }
            if !d.variant.isEmpty, !o.contains(where: { $0.id == d.variant }) { o.append(CharacterChoice(id: d.variant, title: "Missing: \(d.variant)")) }
            o = o.map { CharacterChoice(id: $0.id, title: $0.title, checked: $0.id == d.variant) }
            put(f, \.fineTuneShown, true)
            put(f, \.fineTuneChoices, o)
            put(f, \.fineTuneTitle, o.first(where: \.checked)?.title ?? o[0].title)
        } else {
            put(f, \.fineTuneShown, false)
        }
        let running = self.previewTask != nil
        put(f, \.running, running)
        put(f, \.canPreview, d.problem == nil && !(d.written?.prompt ?? "").isEmpty)
        put(f, \.statusLine, running ? self.status : self.priceLine)
        put(f, \.previewError, self.previewError)

        // The pictures
        let current = self.currentShot, previous = self.previousShot
        if self.comparing, previous == nil { self.comparing = false }
        put(f, \.comparing, self.comparing)
        put(f, \.hasShot, current != nil)
        put(f, \.canCompare, previous != nil)
        put(f, \.hasShots, !self.shots.isEmpty)
        if let s = current {
            put(f, \.shotCaption, "\(s.model.title) · seed \(s.seed)" + (s.costUSD.map { " · $" + String(format: "%.3f", $0) } ?? ""))
            put(f, \.shotPrompt, s.prompt)
            self.pictures.load(prompts.promptPreviewURL(s), pixels: 840, square: false) { [weak self] image in
                guard let self, self.currentShot?.id == s.id else { return }
                put(self.form, \.shotImage, image)
            }
        }
        if self.comparing, let a = previous, let b = current {
            let changes = b.draft.changes(from: a.draft)
            put(f, \.changesLine, changes.isEmpty ? "Same choices" : changes.joined(separator: " · "))
            self.pictures.load(prompts.promptPreviewURL(a), pixels: 600, square: false) { [weak self] image in
                guard let self, self.previousShot?.id == a.id else { return }
                put(self.form, \.beforeImage, image)
            }
            self.pictures.load(prompts.promptPreviewURL(b), pixels: 600, square: false) { [weak self] image in
                guard let self, self.currentShot?.id == b.id else { return }
                put(self.form, \.afterImage, image)
            }
        }
        var strip: [(String, AnyObject)] = []
        for s in self.shots {
            let id = s.id.uuidString
            let item: PreviewShotItem = self.lists.item(id) ?? PreviewShotItem(id: id)
            put(item, \.selected, s.id == current?.id)
            put(item, \.prompt, s.prompt)
            if !item.hasImage {
                self.pictures.load(prompts.promptPreviewURL(s), pixels: 104, square: true) { [weak item] image in
                    guard let item else { return }
                    item.image = image
                    item.hasImage = true
                }
            }
            strip.append((id, item))
        }
        self.lists.setList("shots", strip.map { $0.0 }, items: strip)
    }

    private var priceLine: String {
        guard let prompts = self.prompts else { return "" }
        var s = ""
        if let e = prompts.promptPreviewEstimate(self.draft) {
            s = "≈ $" + String(format: e.usd < 0.01 ? "%.3f" : "%.2f", e.usd) + (e.warm ? " · warm" : " · loads first")
        } else if prompts.gpuServerIDs.isEmpty {
            s = "Add a GPU server in Servers first"
        }
        if self.spent > 0 { s += (s.isEmpty ? "" : " · ") + "spent $" + String(format: "%.3f", self.spent) }
        return s
    }

    private func startPreview() -> Bool {
        guard let prompts = self.prompts, self.previewTask == nil, self.canDraw, self.draft.problem == nil,
              !(self.draft.written?.prompt ?? "").isEmpty else { return false }
        self.previewError = ""
        if !self.draft.keepSeed { self.change { $0.seed = Int.random(in: 0..<Int(Int32.max)) } }
        let d = self.draft
        self.status = "Starting…"
        self.previewTask = Task { [weak self] in
            do {
                let shot = try await prompts.previewPrompt(d) { status in
                    guard let self else { return }
                    self.status = status
                    self.refreshPreview()
                }
                guard let self else { return }
                self.spent += shot.costUSD ?? 0
                self.shots = prompts.promptPreviews()
                self.shownShot = shot.id
                self.comparing = false
            } catch is CancellationError {
            } catch {
                self?.previewError = "\(error)"
            }
            guard let self else { return }
            self.previewTask = nil
            self.write { self.refreshPreview() }
        }
        self.refreshPreview()
        return true
    }

    // MARK: The tree wrote

    /// Automation wrote the builder's fields, as its controls do: read them as the tree's writes are.
    package func fieldsChanged() { self.treeChanged() }

    /// A field typed, a switch flipped, a stepper or slider moved, the sheet closed itself (Escape, a click outside),
    /// the left column resized.
    private func treeChanged() {
        guard !self.mirroring else { return }
        self.write {
            if self.inSheet, self.isOpen, !self.form.sheetShown {
                self.closeSheet()
                return
            }
            guard self.isOpen else { return }
            let f = self.form
            self.setColumnWidth(f.columnWidth)
            if self.lists.form.adult != self.adultSwitch {
                AppDefaults.shared.set(self.lists.form.adult, forKey: CharactersModel.adultOptionsKey)
                self.refresh()
            }
            self.change { d in
                d.isPerson = f.isPerson
                if ["woman", "man", "person"].contains(f.gender) { d.gender = f.gender }
                d.age = min(max(f.age, AgeGuard.minimumAge), 90)
                d.subject = f.subject
                d.faceReference = f.faceReference
                d.action = f.action
                d.place = f.place
                d.text = f.text
                d.triggerWords = f.triggerWords
                d.avoid = f.avoid
                if let a = PromptPreview.Aspect(rawValue: f.aspect) { d.aspect = a }
                d.keepSeed = f.keepSeed
                d.fast = f.fast
                for (i, _) in d.loras.enumerated() {
                    if let item: BuilderLoRAItem = self.lists.item("lora:\(i)") {
                        d.loras[i].strength = (item.strength * 20).rounded() / 20
                    }
                }
            }
        }
        self.updateAnchors()
    }

    /// The left column's width, from the tree: the chips are laid out again for what is inside its padding, in
    /// 40-point steps.
    private func setColumnWidth(_ width: Float) {
        guard width > 0 else { return }
        let w = max(360, ((Double(width) - 40) / 40).rounded(.down) * 40)
        guard w != self.chipWidth else { return }
        self.chipWidth = w
        self.refresh()
    }

    // MARK: Out of the builder: what it asks

    /// What `perform` also takes from the look's chips (`CharactersStore`'s actions, routed here).
    package enum Request: Equatable {
        case builder(PromptBuilderAction)
        case toggleTrait(String)
        case toggleSection(String)
    }

    @discardableResult package func perform(_ action: PromptBuilderAction) -> Bool { self.perform(.builder(action)) }

    /// Does what a button, a chip or a menu asked. False when it can't now (nothing open, no node, no prompt, an
    /// unknown chip or row).
    @discardableResult package func perform(_ request: Request) -> Bool {
        guard self.isOpen, self.app != nil else { return false }
        var done = true
        self.write { done = self.apply(request) }
        self.updateAnchors()
        return done
    }

    private func apply(_ request: Request) -> Bool {
        guard let app = self.app, let prompts = self.prompts else { return false }
        switch request {
        case .toggleTrait(let key):
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let cat = CharacterOptions.category(parts[0]), cat.options.contains(where: { $0.id == parts[1] }) else { return false }
            self.change { $0.traits = CharacterOptions.toggle($0.traits, category: parts[0], option: parts[1]) }
        case .toggleSection(let raw):
            guard CharacterOptions.Section(rawValue: raw) != nil else { return false }
            var open = Set(CharacterOptions.Section.allCases.filter { self.isOpen($0) }.map(\.rawValue))
            if open.contains(raw) { open.remove(raw) } else { open.insert(raw) }
            self.openSections = open
            self.refresh()
        case .builder(let action):
            switch action {
            case .close:
                if self.inSheet {
                    self.closeSheet()
                } else {
                    guard let window = Self.builderWindow(of: self.hostView) else { return false }
                    window.performClose(nil)
                }
            case .engineChat:
                guard self.inSheet, let t = self.target else { return false }
                let wf = app.active
                self.closeSheet()
                _ = app.openPromptDock(t, in: wf)
            case .use:
                guard self.inSheet, let t = self.target, let w = self.draft.written, !w.prompt.isEmpty else { return false }
                let loras = self.draft.loras
                app.mutate("Prompt Builder", undoManager: app.activeUndoManager) { g in
                    try? g.setValue(.string(w.prompt), node: t.id, input: "prompt")
                    if t.takesNegative { try? g.setValue(.string(w.negative), node: t.id, input: "negative") }
                    // The picked LoRAs, wired into the node (ahead of any it already has).
                    if t.loraFamily != nil { PromptBuilderDraft.wireLoRAs(loras, into: t.id, graph: &g) }
                }
                self.closeSheet()
            case .refine:
                guard !self.inSheet, let w = self.draft.written, !w.prompt.isEmpty else { return false }
                app.refineInChat(self.draft, written: w)
            case .copyPrompt:
                guard let p = self.draft.written?.prompt, !p.isEmpty else { return false }
                Self.copy(p)
                self.copied = "prompt"
                self.refresh()
            case .copyNegative:
                guard let n = self.draft.written?.negative, !n.isEmpty else { return false }
                Self.copy(n)
                self.copied = "negative"
                self.refresh()
            case .clearAll:
                let model = self.draft.model
                self.change { d in
                    d = PromptBuilderDraft()
                    d.model = model
                }
            case .setModel(let raw):
                guard !self.lockedModel, let m = PromptModel(rawValue: raw) else { return false }
                self.change { $0.model = m }
                self.change { $0.keepLoRAs(fitting: self.loraFamily, library: self.library) }
            case .setCharacter(let s):
                if s.isEmpty {
                    self.change { $0.detachCharacter() }
                } else {
                    guard let id = UUID(uuidString: s), let c = prompts.charactersModel.character(id) else { return false }
                    let context = prompts.charactersModel.artContext(c)
                    let keep = self.draft.model
                    self.change { d in
                        d.apply(character: c, model: CharacterArt.promptModel(c, context: context), triggerWords: context.triggerWords)
                        if self.lockedModel { d.model = keep }
                    }
                    self.change { $0.keepLoRAs(fitting: self.loraFamily, library: self.library) }
                }
            case .toggleLook:
                self.lookOpen.toggle()
                self.refresh()
            case .toggleChoice(let key):
                let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, let g = PromptCatalog.group(parts[0]), g.field != .place,
                      g.choices.contains(where: { $0.id == parts[1] }) else { return false }
                self.change { $0.picks = PromptCatalog.toggle($0.picks, group: parts[0], choice: parts[1]) }
            case .pickPlace(let id):
                guard let c = PromptCatalog.group("place")?.choices.first(where: { $0.id == id }) else { return false }
                self.change { $0.place = $0.place == c.words ? "" : c.words }
            case .addLoRA:
                let used = Set(self.draft.loras.map(\.id))
                let available = self.availableLoRAs
                guard self.draft.loras.count < PromptPreview.maxLoRAs,
                      let e = available.first(where: { !used.contains($0.id) }) ?? available.first else { return false }
                self.change { $0.loras.append(PromptBuilderLoRA(id: e.id, triggerWords: e.triggerWords)) }
            case .setLoRA(let i, let id):
                guard self.draft.loras.indices.contains(i), self.availableLoRAs.contains(where: { $0.id == id }) else { return false }
                let words = self.library?.item(id)?.triggerWords ?? []
                self.change { d in
                    d.loras[i].id = id
                    d.loras[i].triggerWords = words
                }
            case .removeLoRA(let i):
                guard self.draft.loras.indices.contains(i) else { return false }
                self.change { _ = $0.loras.remove(at: i) }
            case .newSeed:
                self.change { $0.seed = Int.random(in: 0..<Int(Int32.max)) }
            case .setFineTune(let v):
                guard PromptPreview.takesFineTune(self.draft.model) else { return false }
                let base = v.isEmpty ? nil : self.library?.item(v)?.baseModel
                self.change { d in
                    d.variant = v
                    // An SDXL fine-tune also sets the prompt model to its Civitai base (Pony, Illustrious quality tags).
                    if [.sdxl, .sdxlPony, .sdxlIllustrious].contains(d.model), !self.lockedModel { d.model = PromptModel.sdxl(baseModel: base) }
                }
            case .preview:
                return self.startPreview()
            case .stopPreview:
                guard let task = self.previewTask else { return false }
                task.cancel()
            case .showShot(let id):
                guard let s = self.shot(id) else { return false }
                self.shownShot = s.id
                self.comparing = false
                self.refreshPreview()
            case .compare:
                guard self.previousShot != nil else { return false }
                self.comparing = true
                self.refreshPreview()
            case .endCompare:
                self.comparing = false
                self.refreshPreview()
            case .useShot(let id):
                // Back to that picture's choices (the model stays when the builder writes into a node).
                guard let s = self.shot(id) else { return false }
                let keep = self.draft.model
                self.change { d in
                    d = s.draft
                    if self.lockedModel { d.model = keep }
                }
            case .openShot(let id):
                guard let s = self.shot(id) else { return false }
                NSWorkspace.shared.open(prompts.promptPreviewURL(s))
            case .revealShot(let id):
                guard let s = self.shot(id) else { return false }
                NSWorkspace.shared.activateFileViewerSelecting([prompts.promptPreviewURL(s)])
            case .copyShotImage(let id):
                guard let s = self.shot(id), let image = NSImage(contentsOf: prompts.promptPreviewURL(s)) else { return false }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
            case .copyShotPrompt(let id):
                guard let s = self.shot(id) else { return false }
                Self.copy(s.prompt)
            case .deleteShot(let id):
                guard let s = self.shot(id) else { return false }
                prompts.deletePromptPreview(s)
                self.shots = prompts.promptPreviews()
                if self.shownShot == s.id { self.shownShot = nil }
                self.lists.prune { $0 != s.id.uuidString }
                self.refreshPreview()
            }
        }
        return true
    }

    private static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private static func builderWindow(of view: NSView?) -> NSWindow? {
        view?.window ?? NSApp.windows.first { $0.isVisible && $0.title == "Prompt Builder" }
    }

    /// The window is up (its NSWindow, visible).
    package var windowShown: Bool { !self.inSheet && self.isOpen && Self.builderWindow(of: self.hostView)?.isVisible == true }

    // MARK: The anchors

    /// `prompt-builder-engine-chat` (the sheet), `prompt-builder-refine` (the window), `prompt-builder-add-lora` and
    /// `prompt-preview-fast`, as the SwiftUI builder's were: read when asked, from the tree's frames.
    private func updateAnchors() {
        var names: Set<String> = []
        if self.isOpen {
            let f = self.form
            if self.inSheet {
                names.insert("prompt-builder-engine-chat")
                self.anchor("prompt-builder-engine-chat") { [weak self] in self?.form.engineChatFrame }
            } else {
                names.insert("prompt-builder-refine")
                self.anchor("prompt-builder-refine") { [weak self] in self?.form.refineFrame }
            }
            if f.lorasShown {
                names.insert("prompt-builder-add-lora")
                self.anchor("prompt-builder-add-lora") { [weak self] in self?.form.addLoRAFrame }
            }
            if f.fastShown && f.canDraw {
                names.insert("prompt-preview-fast")
                self.anchor("prompt-preview-fast") { [weak self] in self?.form.fastFrame }
            }
        }
        // A name the other builder holds stays its.
        let other = self.inSheet ? Self.window : Self.sheet
        for gone in self.anchorNames.subtracting(names) where !(other?.anchorNames.contains(gone) ?? false) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    /// A frame of the tree, on the screen: in the sheet over the main window, or in the builder's window.
    private func anchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        let inSheet = self.inSheet
        let window: @MainActor () -> NSWindow? = { [weak self] in
            if inSheet {
                var w = EditorBridge.canvasView?.window
                while let s = w?.attachedSheet { w = s }
                return w === EditorBridge.canvasView?.window ? nil : w
            }
            return Self.builderWindow(of: self?.hostView)
        }
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = frame(), f.z > 0, f.w > 0, let window = window(), let view = window.contentView else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { window() } })
    }
}
