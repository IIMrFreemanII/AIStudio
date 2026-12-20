import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import Foundation
import MetalGraphicsLib
import MGStudios

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The character creator's option groups as MGStudios' trait lists (`traits:<group>` in a `CharactersStore`): each
/// category as rows of chips laid out by width, the look's folding sections, the 18+ switch and the intimate details.
/// The character sheets (`CharactersBridge`) and the Prompt Builder's look (`PromptBuilderBridge`) fill theirs with it.
@MainActor
struct TraitLists {
    let store: CharactersStore
    let traits: [String: [String]]
    let gender: String
    let adult: Bool
    /// The chips' row width.
    let width: Double
    let isOpen: (CharacterOptions.Section) -> Bool
    /// Hands `set` a small copy of an option's example photo.
    let picture: (URL, @escaping @MainActor (NSImage) -> Void) -> Void

    /// "man", "woman" or "any": the options a category shows differ by it.
    private var genderKey: String {
        let g = self.gender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["man", "woman"].contains(g) ? g : "any"
    }

    private func shown(_ cats: [CharacterOptions.Category]) -> [CharacterOptions.Category] {
        cats.filter { !CharacterOptions.options($0, gender: self.gender).isEmpty }
    }

    /// The lists of `groups` and, with `look`, the look's; then what is picked.
    func build(groups: [CharacterOptions.Group], look: Bool) {
        for group in groups {
            let entries = self.shown(CharacterOptions.categories(group)).map(self.category)
            self.store.setList("traits:" + group.rawValue, entries.map { $0.0 }, items: entries)
        }
        if look { self.buildLook() }
        Self.refreshPicks(self.store, traits: self.traits, widths: [Int(self.width)])
    }

    /// The look: its folding sections, the 18+ switch and, when it is on, the intimate details.
    private func buildLook() {
        var look: [(String, AnyObject)] = []
        for section in CharacterOptions.Section.allCases {
            let cats = self.shown(CharacterOptions.categories(section))
            guard !cats.isEmpty else { continue }
            let id = "section:" + section.rawValue
            let header: TraitEntryItem = self.store.item(id) ?? TraitEntryItem(id: id)
            put(header, \.kind, "section")
            put(header, \.title, section.title)
            let open = self.isOpen(section)
            put(header, \.open, open)
            look.append((id, header))
            if open { look += cats.map(self.category) }
        }
        let toggle: TraitEntryItem = self.store.item("adult") ?? TraitEntryItem(id: "adult")
        put(toggle, \.kind, "adult")
        look.append(("adult", toggle))
        if self.adult {
            let cats = self.shown(CharacterOptions.categories(.intimate))
            if !cats.isEmpty {
                let note: TraitEntryItem = self.store.item("note:intimate") ?? TraitEntryItem(id: "note:intimate")
                put(note, \.kind, "note")
                put(note, \.title, "18+ details: only written into photos that show them")
                look.append(("note:intimate", note))
                look += cats.map(self.category)
            }
        }
        self.store.setList("traits:look", look.map { $0.0 }, items: look)
    }

    private func category(_ cat: CharacterOptions.Category) -> (String, AnyObject) {
        let id = "cat:\(cat.id):\(self.genderKey):\(Int(self.width))"
        let entry: TraitEntryItem = self.store.item(id) ?? TraitEntryItem(id: id)
        put(entry, \.kind, "category")
        put(entry, \.title, cat.title)
        put(entry, \.detail, cat.max > 1 ? "up to \(cat.max)" : "")
        let options = CharacterOptions.options(cat, gender: self.gender)
        let photo = CharacterOptions.photoCategories.contains(cat.id)
        var widths: [(String, Double)] = []
        var chips: [(String, AnyObject)] = []
        for o in options {
            let chipID = "chip:\(cat.id)/\(o.id)"
            let chip: TraitChipItem = self.store.item(chipID) ?? TraitChipItem(id: chipID)
            put(chip, \.category, cat.id)
            put(chip, \.option, o.id)
            put(chip, \.label, o.label)
            let hint = CharacterOptions.hint(category: cat.id, option: o.id)
            put(chip, \.hintLine, hint.isEmpty ? o.label : "\(o.label): \(hint)")
            let tile = photo ? OptionImages.url(category: cat.id, option: o.id, gender: self.gender) : nil
            put(chip, \.hasTile, tile != nil)
            if let tile {
                self.picture(tile) { [weak chip] image in chip?.tile = image }
            }
            var extra = 0.0
            switch CharacterOptions.visual(category: cat.id, option: o.id) {
            case .swatch(let hex):
                put(chip, \.swatch, Self.color(hex))
                put(chip, \.hasSwatch, true)
                put(chip, \.symbol, "")
                extra = 17
            case .symbol(let name):
                put(chip, \.hasSwatch, false)
                put(chip, \.symbol, name)
                extra = 16
            default:
                put(chip, \.hasSwatch, false)
                put(chip, \.symbol, "")
            }
            widths.append((chipID, tile != nil ? Double(TraitChip.tileWidth) : ChipRows.chipWidth(o.label, extra: extra)))
            chips.append((chipID, chip))
        }
        self.store.setItems(chips)
        entry.chipRows = ChipRows.rows(widths, width: self.width, spacing: photo ? 8 : 6)
        put(entry, \.tiles, photo && widths.contains { $0.1 == Double(TraitChip.tileWidth) })
        return (id, entry)
    }

    /// What is picked: the chips, each category's hint line (for the entries laid out at `widths`) and each section's
    /// count.
    static func refreshPicks(_ store: CharactersStore, traits: [String: [String]], widths: [Int]) {
        for cat in CharacterOptions.all {
            let picked = traits[cat.id] ?? []
            for o in cat.options {
                guard let chip: TraitChipItem = store.item("chip:\(cat.id)/\(o.id)") else { continue }
                let on = picked.contains(o.id)
                put(chip, \.picked, on)
                let hint = CharacterOptions.hint(category: cat.id, option: o.id)
                put(chip, \.help, (on ? "Drop “\(o.label)”" : "Pick “\(o.label)”") + (hint.isEmpty ? "" : ": \(hint)"))
            }
            let line: String = {
                guard let id = picked.last, let o = cat.options.first(where: { $0.id == id }) else { return "" }
                let hint = CharacterOptions.hint(category: cat.id, option: o.id)
                return hint.isEmpty ? o.label : "\(o.label): \(hint)"
            }()
            for key in ["man", "woman", "any"] {
                for width in widths {
                    if let entry: TraitEntryItem = store.item("cat:\(cat.id):\(key):\(width)") { put(entry, \.pickHint, line) }
                }
            }
        }
        for section in CharacterOptions.Section.allCases {
            if let header: TraitEntryItem = store.item("section:" + section.rawValue) {
                let n = CharacterOptions.categories(section).reduce(0) { $0 + (traits[$1.id]?.count ?? 0) }
                put(header, \.detail, n > 0 ? "\(n) picked" : "")
            }
        }
    }

    /// "#RRGGBB" as a colour (gray when it doesn't parse): a hair, eye or skin colour's own swatch.
    static func color(_ hex: String) -> SIMD4<Float> {
        guard hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else {
            return SIMD4(0.5, 0.5, 0.5, 1) // design: an option's colour swatch, the option's own colour
        }
        return SIMD4(Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255, 1) // design: the option's own colour
    }
}

/// Small copies of pictures, made off main and kept by file, size and change date.
@MainActor
final class PictureCache {
    private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    /// Hands `set` a small copy of the picture (at once when it is made already).
    func load(_ url: URL, pixels: Int, square: Bool, revision: Int = 0, _ set: @escaping @MainActor (NSImage) -> Void) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)#\(pixels)#\(square)#\(modified)#\(revision)"
        if let hit = self.images[key] {
            set(hit)
            return
        }
        guard !self.loading.contains(key) else { return }
        self.loading.insert(key)
        Task { [weak self] in
            let image = await Task.detached(priority: .utility) { () -> NSImage? in
                CharactersBridge.thumbnail(url, pixels: pixels, square: square)
            }.value
            guard let self else { return }
            self.loading.remove(key)
            guard let image else { return }
            self.images[key] = image
            set(image)
        }
    }
}
