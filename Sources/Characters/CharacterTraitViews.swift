import AIStudioLibrary
import AppKit
import CharacterCore
import MGDesign
import SwiftUI

// The SwiftUI trait chips stay for the Prompt Builder's character look (PromptStudio's `PromptBuilderView`) until it
// moves to MetalGraphics (docs/metalgraphics-migration-plan.md, 5.9); the character sheets draw MGStudios' own.

/// One option category as a row of chips: tap to pick, tap again to drop. A pick-one category swaps its choice; a full
/// one drops its oldest pick. Look options show their bundled example photo as a tile, colors a swatch, and jobs and
/// habits an icon; every option's hint shows under the row while it's hovered (and in its tooltip).
package struct TraitChips: View {
    package let category: CharacterOptions.Category
    @Binding package var c: CharactersModel.Companion
    /// The option under the pointer: its hint shows under the row.
    @State private var hovered: String?

    package static let tileSize = CGSize(width: 76, height: 112)

    private var picked: [String] { c.traits[category.id] ?? [] }
    private var options: [CharacterOptions.Option] { CharacterOptions.options(category, gender: c.gender) }

    /// "Label: hint" for the hovered option, else the latest pick.
    private var hintLine: String? {
        guard let id = hovered ?? picked.last, let o = category.options.first(where: { $0.id == id }) else { return nil }
        let hint = CharacterOptions.hint(category: category.id, option: o.id)
        return hint.isEmpty ? o.label : "\(o.label): \(hint)"
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(category.title).foregroundStyle(MG.label)
                if category.max > 1 {
                    Text("up to \(category.max)").font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
                }
            }
            MGFlowLayout(spacing: CharacterOptions.photoCategories.contains(category.id) ? 8 : 6) {
                ForEach(options) { o in item(o, on: picked.contains(o.id)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Always there (a space when empty), so hovering doesn't move the rows below.
            Text(hintLine ?? " ").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func item(_ o: CharacterOptions.Option, on: Bool) -> some View {
        Group {
            if CharacterOptions.photoCategories.contains(category.id),
               let image = OptionImages.image(category: category.id, option: o.id, gender: c.gender) {
                tile(o, image: image, on: on)
            } else {
                chip(o, on: on)
            }
        }
        .onHover { inside in
            if inside { hovered = o.id } else if hovered == o.id { hovered = nil }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityHint(CharacterOptions.hint(category: category.id, option: o.id))
        .mgHelp(helpText(o, on: on))
    }

    private func helpText(_ o: CharacterOptions.Option, on: Bool) -> String {
        let hint = CharacterOptions.hint(category: category.id, option: o.id)
        return (on ? "Drop “\(o.label)”" : "Pick “\(o.label)”") + (hint.isEmpty ? "" : ": \(hint)")
    }

    private func toggle(_ o: CharacterOptions.Option) {
        c.traits = CharacterOptions.toggle(c.traits, category: category.id, option: o.id)
    }

    private func tile(_ o: CharacterOptions.Option, image: NSImage, on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button { toggle(o) } label: {
            VStack(spacing: 4) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .frame(width: Self.tileSize.width, height: Self.tileSize.height)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(on ? MG.accent : MG.border, lineWidth: on ? 2.5 : 1))
                    .overlay(alignment: .topTrailing) {
                        if on {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(MG.accentForeground, MG.accent).padding(4)
                        }
                    }
                Text(o.label).font(.mgFootnote).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(on ? MG.accent : MG.label)
                    .frame(width: Self.tileSize.width)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func chip(_ o: CharacterOptions.Option, on: Bool) -> some View {
        Button { toggle(o) } label: {
            HStack(spacing: 5) {
                switch CharacterOptions.visual(category: category.id, option: o.id) {
                case .swatch(let hex):
                    Circle().fill(Self.color(hex)).frame(width: 12, height: 12)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
                case .symbol(let name):
                    Image(systemName: name).font(.system(size: 11))
                case .photo, .none:
                    EmptyView()
                }
                Text(o.label).font(.mgFootnote).lineLimit(1)
            }
            .foregroundStyle(on ? MG.accentForeground : MG.label)
            .padding(.horizontal, 10).frame(height: 26)
            .background(Capsule().fill(on ? MG.accent : MG.fill))
            .mgHairline(Capsule(), color: on ? MG.accent : MG.border)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// "#RRGGBB" as a color (gray when it doesn't parse).
    package static func color(_ hex: String) -> Color {
        guard hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else { return .gray }
        return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
                     blue: Double(v & 0xFF) / 255)
    }
}

/// Every category of one option group, then (when given) a free-text field for what the chips don't cover. The look
/// group is laid out in folding sections (hair, face, body, style), then the 18+ switch and, when it is on, the
/// intimate details.
package struct TraitGroupView: View {
    package let group: CharacterOptions.Group
    @Binding package var c: CharactersModel.Companion
    package var detailsTitle: String? = nil
    package var details: Binding<String>? = nil
    package init(group: CharacterOptions.Group, c: Binding<CharactersModel.Companion>, detailsTitle: String? = nil,
                 details: Binding<String>? = nil) {
        self.group = group; _c = c; self.detailsTitle = detailsTitle; self.details = details
    }
    @AppStorage(CharactersModel.adultOptionsKey, store: AppDefaults.shared) private var adult = false
    /// Open look sections; nil until the user folds one: Hair and those with picks start open.
    @State private var open: Set<CharacterOptions.Section>?

    /// A category with nothing for this gender (Breasts for a man) isn't shown.
    private func shown(_ cats: [CharacterOptions.Category]) -> [CharacterOptions.Category] {
        cats.filter { !CharacterOptions.options($0, gender: c.gender).isEmpty }
    }

    private func picks(_ section: CharacterOptions.Section) -> Int {
        CharacterOptions.categories(section).reduce(0) { $0 + (c.traits[$1.id]?.count ?? 0) }
    }

    private var openSections: Set<CharacterOptions.Section> {
        open ?? Set(CharacterOptions.Section.allCases.filter { $0 == .hair || picks($0) > 0 })
    }

    package var body: some View {
        if group == .look {
            ForEach(CharacterOptions.Section.allCases, id: \.self) { section in
                let cats = shown(CharacterOptions.categories(section))
                if !cats.isEmpty { sectionView(section, cats) }
            }
            Toggle("Show 18+ options", isOn: $adult)
                .mgHelp("Intimate body details, used only in photos that show them, and the Prompt Builder's Nudity choices")
            if adult {
                let cats = shown(CharacterOptions.categories(.intimate))
                if !cats.isEmpty {
                    Text("18+ details: only written into photos that show them").font(.mgFootnote)
                        .foregroundStyle(MG.secondaryLabel)
                    ForEach(cats) { TraitChips(category: $0, c: $c) }
                }
            }
        } else {
            ForEach(shown(CharacterOptions.categories(group))) { TraitChips(category: $0, c: $c) }
        }
        if let details, let detailsTitle {
            VStack(alignment: .leading, spacing: 6) {
                Text(detailsTitle).foregroundStyle(MG.label)
                MGTextEditor(text: details).frame(height: 52)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private func sectionView(_ section: CharacterOptions.Section, _ cats: [CharacterOptions.Category]) -> some View {
        let isOpen = openSections.contains(section)
        Button {
            var o = openSections
            if isOpen { o.remove(section) } else { o.insert(section) }
            open = o
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 10))
                Text(section.title).font(.mgCallout.weight(.semibold)).foregroundStyle(MG.label)
                let n = picks(section)
                if n > 0 { Text("\(n) picked").font(.mgFootnote).foregroundStyle(MG.secondaryLabel) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
        if isOpen { ForEach(cats) { TraitChips(category: $0, c: $c) } }
    }
}
