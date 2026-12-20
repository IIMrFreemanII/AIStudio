import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// A character's profile photo in a circle, or their initial on a colour from their name when they have none.
@Component
public final class CharacterAvatar: SingleChildElement {
    @Bindable let avatar: CharacterAvatarModel
    let size: Float

    /// The palette hues a name picks from.
    static let hues: [ThemeHue] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .mint]

    public init(avatar: CharacterAvatarModel, size: Float = 32) {
        self.avatar = avatar
        self.size = size
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack {
            if self.avatar.hasPhoto {
                Image(nsImage: self.avatar.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: self.size, height: self.size)
                    .clipShape(.circle)
                    .border(.separator, width: 0.5, in: .circle)
            } else {
                Text(self.avatar.initial)
                    .font(.system(size: self.size * 0.46, weight: .semibold))
                    .foregroundColor(CharacterAvatar.color(self.avatar.hue, 1))
                    .frame(width: self.size, height: self.size)
                    .background(CharacterAvatar.color(self.avatar.hue, 0.18), in: .circle)
                    .border(CharacterAvatar.color(self.avatar.hue, 0.5), width: 1, in: .circle)
            }
        }
        .frame(width: self.size, height: self.size)
    }

    static func color(_ index: Int, _ alpha: Float) -> float4 {
        .hue(Self.hues[((index % Self.hues.count) + Self.hues.count) % Self.hues.count], alpha: alpha)
    }
}

/// File ▸ New Character Chat…: your characters, and the templates to start from; New Character starts the creator,
/// New Group Chat picks two to four of yours. The editor, the creator and the memory sheet show over it.
@Component
public final class CharacterGallery: SingleChildElement {
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    /// A card's width: two across the 720-point sheet.
    static let cardWidth: Float = 336

    public init(store: CharactersStore = .shared) {
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Characters").font(Theme.current.typography.title2)
                Spacer()
                if !self.sheets.picking {
                    Button(action: { self.store.request(.startPicking) }) {
                        HStack(spacing: 6) {
                            Image(nsImage: ChatIcons.symbol("person.3")).renderingMode(.template)
                            Text("New Group Chat")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!self.sheets.canGroup)
                    .accessibilityLabel("New Group Chat")
                    .help(self.sheets.groupHelp)
                }
                Button(action: { self.store.request(.newCharacter) }) {
                    HStack(spacing: 6) {
                        Image(icon: .plus)
                        Text("New Character")
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("New Character")
                .help("Make a character step by step: looks, personality, habits, photo and voice")
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.newPlaced)
            }
            .padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(self.sheets.picking ? "Who's in the group chat? Pick two to four." : "Your characters")
                            .font(Theme.current.typography.headline)
                        if self.sheets.hasMine {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                                CharacterRows(store: self.store, list: "mine") { row in
                                    CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: 12) { id in
                                        CharacterGallery.card(self.store, id)
                                    }
                                }
                            }
                        } else {
                            VStack(spacing: 8) {
                                Image(nsImage: ChatIcons.symbol("heart", size: 26)).renderingMode(.template)
                                    .foregroundColor(.tertiaryLabel)
                                Text("No characters yet").font(Theme.current.typography.headline)
                                Text("Start from a template below, or write your own.").foregroundColor(.secondaryLabel)
                            }
                            .frame(maxWidth: .infinity, minHeight: 170, maxHeight: 170)
                        }
                    }
                    if !self.sheets.picking {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Start from a template").font(Theme.current.typography.headline)
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                                CharacterRows(store: self.store, list: "templates") { row in
                                    CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: 12) { id in
                                        CharacterGallery.card(self.store, id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.groupedBackground)
            Divider()
            HStack(spacing: 8) {
                Spacer()
                if self.sheets.picking {
                    Button("Cancel") { self.store.request(.cancelPicking) }
                        .buttonStyle(.bordered)
                        .help("Back to your characters")
                    Button(self.sheets.startTitle) { self.store.request(.startGroup) }
                        .buttonStyle(.borderedProminent)
                        .disabled(self.sheets.pickedCount < 2)
                        .help("Start a chat with the characters you ticked; they answer in turn")
                }
                Button("Close") { self.store.request(.closeGallery) }
                    .buttonStyle(.bordered)
                    .help("Close the gallery")
            }
            .padding(14)
        }
        .frame(width: 720, height: 600)
        .sheet(isPresented: $sheets.editorInGallery) { CharacterEditor(store: self.store) }
        .sheet(isPresented: $sheets.creatorInGallery) { CharacterCreator(store: self.store) }
        .sheet(isPresented: $sheets.memoryInGallery) { CharacterMemorySheet(store: self.store) }
    }

    func newPlaced(_ frame: SIMD4<Float>) { self.sheets.newCharacterFrame = frame }

    /// A card: a pick card while a group chat's cast is chosen (yours only), else Chat and Edit (or Use).
    static func card(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: CharacterCardItem = store.item(id) else { return EmptyElement() }
        return CharacterCard(store: store, item: item)
    }
}

/// A character card: their picture, name, age and gender and personality, then Chat and Edit (Use for a template).
/// While a group chat's cast is chosen, a click ticks yours in and out.
@Component
public final class CharacterCard: SingleChildElement {
    @Bindable let item: CharacterCardItem
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore, item: CharacterCardItem) {
        self.item = item
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topLeading) {
            if self.sheets.picking && self.item.mine {
                Button(action: self.togglePick) {
                    HStack(spacing: 10) {
                        Image(nsImage: ChatIcons.symbol(self.item.picked ? "checkmark.circle.fill" : "circle", size: 17))
                            .renderingMode(.template)
                            .foregroundColor(self.item.picked ? .accent : .tertiaryLabel)
                        VList(spacing: 0, items: self.slot) { _ in CharacterAvatar(avatar: self.item.avatar, size: 32) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(self.item.name).font(Theme.current.typography.headline).lineLimit(1)
                            Text(self.item.personality).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .frame(width: CharacterGallery.cardWidth, alignment: .leading)
                    .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
                    .border(self.item.picked ? .accent : .separator, width: self.item.picked ? 1.5 : 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
                }
                .buttonStyle(.plain)
                .disabled(!self.item.pickable)
                .accessibilityLabel(self.item.name)
                .help(self.item.pickHelp)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        VList(spacing: 0, items: self.slot) { _ in CharacterAvatar(avatar: self.item.avatar, size: 56) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(self.item.name).font(Theme.current.typography.headline).lineLimit(1)
                            Text(self.item.detail).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel).lineLimit(1)
                            Text(self.item.personality).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        }
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        if self.item.mine {
                            Button("Chat") { self.chat() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityLabel("Chat with \(self.item.name)")
                                .help("Open your chat with \(self.item.name)")
                            Button("Edit") { self.edit() }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Edit \(self.item.name)")
                                .help("Change \(self.item.name)'s persona and settings")
                        } else {
                            Button("Use") { self.use() }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Use \(self.item.name)")
                                .help("Make your own character from this template, step by step")
                        }
                    }
                }
                .padding(12)
                .frame(width: CharacterGallery.cardWidth, alignment: .leading)
                .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
                .border(.separator, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
            }
        }
    }

    var key: String { String(self.item.id.drop { $0 != ":" }.dropFirst()) }

    func chat() { self.store.request(.chat(self.key)) }
    func edit() { self.store.request(.edit(self.key)) }
    func use() { self.store.request(.useTemplate(self.key)) }
    func togglePick() { self.store.request(.togglePick(self.key)) }
}

/// The window's character sheets, in a one-point corner of its tree (`MainWindowStore.addSheetHost`): the gallery, and
/// the editor, the creator and the memory sheet when the gallery is not up (over it they are the gallery's).
@Component
public final class CharacterSheets: SingleChildElement {
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore

    public init(store: CharactersStore = .shared) {
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        EmptyElement()
            .frame(width: 1, height: 1)
            .sheet(isPresented: $sheets.galleryShown) { CharacterGallery(store: self.store) }
            .sheet(isPresented: $sheets.editorShown) { CharacterEditor(store: self.store) }
            .sheet(isPresented: $sheets.creatorShown) { CharacterCreator(store: self.store) }
            .sheet(isPresented: $sheets.memoryShown) { CharacterMemorySheet(store: self.store) }
    }
}
