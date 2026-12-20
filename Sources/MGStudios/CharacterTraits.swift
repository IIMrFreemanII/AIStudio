import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// One option group's list (`traits:<group>` in the store): each category as rows of chips (tap to pick, tap again
/// to drop), the look's folding sections and the notes between them. The bridge lays the chips out in rows by width
/// and keeps what is picked.
enum CharacterTraitList {
    static func make(_ store: CharactersStore, _ group: String) -> UIElement {
        CharacterRows(store: store, list: "traits:" + group) { id in CharacterTraitList.entry(store, id) }
    }

    static func entry(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: TraitEntryItem = store.item(id) else { return EmptyElement() }
        switch item.kind {
        case "section": return TraitSectionHeader(store: store, item: item)
        case "adult": return CharacterAdultToggle(store: store)
        case "note":
            return Text(item.title).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
        default: return TraitCategoryView(store: store, item: item)
        }
    }
}

/// Show 18+ options: intimate body details, for every character.
@Component
public final class CharacterAdultToggle: SingleChildElement {
    @Bindable let form: CharacterFormModel

    public init(store: CharactersStore) {
        self.form = store.form
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Toggle("Show 18+ options", isOn: $form.adult)
            .help("Intimate body details, used only in photos that show them, and the Prompt Builder's Nudity choices")
            .padding(.top, 6)
    }
}

/// A look section's header (Hair, Face, Body, Style): a click folds it; it says how many of its options are picked.
@Component
public final class TraitSectionHeader: SingleChildElement {
    @Bindable let item: TraitEntryItem
    let store: CharactersStore

    public init(store: CharactersStore, item: TraitEntryItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.toggle) {
            HStack(spacing: 6) {
                if self.item.open {
                    Image(icon: .chevronDown).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                } else {
                    Image(icon: .chevronRight).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                }
                Text(self.item.title).font(Theme.current.typography.headline)
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.title)
        .help(self.item.open ? "Fold \(self.item.title)" : "Show \(self.item.title)")
        .padding(.top, 4)
    }

    func toggle() { self.store.request(.toggleSection(String(self.item.id.dropFirst(8)))) }
}

/// A category: its title (and "up to 3"), its chips row by row, and the hint of the option under the pointer, else
/// of the latest pick (always a line, so hovering doesn't move what is below).
@Component
public final class TraitCategoryView: SingleChildElement {
    @Bindable let item: TraitEntryItem
    let store: CharactersStore
    @State var rows: [ModelsRowID]

    public init(store: CharactersStore, item: TraitEntryItem) {
        self.item = item
        self.store = store
        self.rows = item.chipRows.map { ModelsRowID("chips:" + $0.joined(separator: "|")) }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(self.item.title).font(Theme.current.typography.body)
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
            }
            VList(alignment: .leading, spacing: self.item.tiles ? 8 : 6, items: self.rows) { row in
                CharacterCellRow(cells: CharacterCellRow.cells(of: row.id), spacing: self.item.tiles ? 8 : 6) { id in
                    TraitCategoryView.chip(self.store, self.item, id)
                }
            }
            Text(self.item.hoverHint.isEmpty ? (self.item.pickHint.isEmpty ? " " : self.item.pickHint) : self.item.hoverHint)
                .font(Theme.current.typography.footnote)
                .foregroundColor(.secondaryLabel)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func chip(_ store: CharactersStore, _ entry: TraitEntryItem, _ id: String) -> UIElement {
        guard let item: TraitChipItem = store.item(id) else { return EmptyElement() }
        return TraitChip(store: store, entry: entry, item: item)
    }
}

/// An option: a chip (a colour's swatch or a symbol before its label), or a tile with its example picture. Picked,
/// it is on the accent.
@Component
public final class TraitChip: SingleChildElement {
    @Bindable let item: TraitChipItem
    let entry: TraitEntryItem
    let store: CharactersStore

    /// A picture tile's size, as the SwiftUI chips had it.
    public static let tileWidth: Float = 76
    public static let tileHeight: Float = 112
    public static let chipHeight: Float = 26

    public init(store: CharactersStore, entry: TraitEntryItem, item: TraitChipItem) {
        self.item = item
        self.entry = entry
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack {
            if self.item.hasTile {
                Button(action: self.toggle) {
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: self.item.tile)
                                .resizable()
                                .scaledToFill()
                                .frame(width: TraitChip.tileWidth, height: TraitChip.tileHeight)
                                .clipShape(.rect(cornerRadius: 8))
                                .border(self.item.picked ? .accent : .border, width: self.item.picked ? 2.5 : 1, in: .rect(cornerRadius: 8))
                            if self.item.picked {
                                Image(nsImage: ChatIcons.symbol("checkmark.circle.fill", size: 15)).renderingMode(.template)
                                    .foregroundColor(.accent)
                                    .padding(4)
                            }
                        }
                        Text(self.item.label)
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(self.item.picked ? .accent : .label)
                            .lineLimit(1)
                            .frame(width: TraitChip.tileWidth)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(self.item.label)
                .help(self.item.help)
            } else {
                Button(action: self.toggle) {
                    HStack(spacing: 5) {
                        if self.item.hasSwatch {
                            EmptyElement()
                                .frame(width: 12, height: 12)
                                .background(self.item.swatch, in: .circle)
                                .border(.border, width: 0.5, in: .circle)
                        }
                        if !self.item.symbol.isEmpty {
                            Image(nsImage: ChatIcons.symbol(self.item.symbol)).renderingMode(.template)
                                .foregroundColor(self.item.picked ? .accentForeground : .label)
                        }
                        Text(self.item.label)
                            .font(Theme.current.typography.subheadline)
                            .foregroundColor(self.item.picked ? .accentForeground : .label)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: TraitChip.chipHeight)
                    .background(self.item.picked ? .accent : .fill, in: .capsule)
                    .border(self.item.picked ? .accent : .border, width: 0.5, in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(self.item.label)
                .help(self.item.help)
            }
        }
        .onHover { inside, _ in self.hovered(inside) }
    }

    func toggle() { self.store.request(.toggleTrait(self.item.category + "/" + self.item.option)) }

    /// Its hint shows under the row while the pointer is on it.
    func hovered(_ inside: Bool) {
        if inside {
            self.entry.hoverHint = self.item.hintLine
        } else if self.entry.hoverHint == self.item.hintLine {
            self.entry.hoverHint = ""
        }
    }
}
