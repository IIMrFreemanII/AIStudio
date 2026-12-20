import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// What a character remembers about the user: how close they are, the facts they know, the photos they sent and the
/// story so far. Everything can be corrected; Save writes it back.
@Component
public final class CharacterMemorySheet: SingleChildElement {
    @Bindable let memory: CharacterMemoryModel
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore = .shared) {
        self.memory = store.memory
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VList(spacing: 0, items: self.slot) { _ in CharacterAvatar(avatar: self.memory.avatar, size: 28) }
                Text(self.memory.title).font(Theme.current.typography.title3).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider()
            Form {
                Section("Relationship") {
                    Picker("Stage", selection: $memory.stage) {
                        Text("Strangers").tag("strangers")
                        Text("Flirting").tag("flirting")
                        Text("Dating").tag("dating")
                        Text("Partners").tag("partners")
                    }
                    .pickerStyle(.segmented)
                    .help("How close you two are")
                    HStack(spacing: 10) {
                        Slider("Affection", value: $memory.affection, in: 0 ... 100, step: 1)
                            .help("How much they like you, 0 to 100")
                        Text("\(Int(self.memory.affection.rounded()))").foregroundColor(.secondaryLabel).frame(width: 30, alignment: .trailing)
                    }
                    TextField("Mood", text: $memory.mood, prompt: "Mood")
                }
                Section("What they know about you") {
                    if self.memory.factsEmpty {
                        Text("Nothing yet. They pick things up as you chat.").foregroundColor(.secondaryLabel)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        CharacterRows(store: self.store, list: "facts") { id in CharacterMemorySheet.fact(self.store, id) }
                    }
                    HStack(spacing: 8) {
                        TextField("", text: $memory.newFact, prompt: "Add something they should know")
                            .onSubmit { self.store.request(.addFact) }
                            .frame(maxWidth: .infinity)
                        Button("Add") { self.store.request(.addFact) }
                            .buttonStyle(.bordered)
                            .disabled(self.memory.newFact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .help("Add this to what they know about you")
                    }
                }
                Section("Album", footer: "Click a photo to open it.") {
                    if self.memory.albumEmpty {
                        Text("Photos they send appear here.").foregroundColor(.secondaryLabel)
                    } else {
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            CharacterRows(store: self.store, list: "album") { row in
                                CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: 10) { id in
                                    CharacterMemorySheet.albumItem(self.store, id)
                                }
                            }
                        }
                    }
                }
                Section("Your story so far", footer: self.memory.spent) {
                    TextEditor(text: $memory.summary).lineWrapping(.soft).label("Your story so far").frame(height: 110)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.store.request(.cancelMemory) }
                    .buttonStyle(.bordered)
                    .help("Close without saving")
                Button("Save") { self.store.request(.saveMemory) }
                    .buttonStyle(.borderedProminent)
                    .help("Save these changes to their memory")
            }
            .padding(14)
        }
        .frame(width: 560, height: 680)
        .alert(self.sheets.alertTitle, isPresented: $sheets.alertShown) {
            CharacterEditor.alertButtons(self.store)
        } message: {
            Text(self.sheets.alertMessage)
        }
    }

    static func fact(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: MemoryFactItem = store.item(id) else { return EmptyElement() }
        return MemoryFactRow(store: store, item: item)
    }

    static func albumItem(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: AlbumEntryItem = store.item(id) else { return EmptyElement() }
        return AlbumThumb(store: store, item: item)
    }
}

/// A fact: its text and Forget This.
@Component
public final class MemoryFactRow: SingleChildElement {
    @Bindable let item: MemoryFactItem
    let store: CharactersStore

    public init(store: CharactersStore, item: MemoryFactItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.text).font(Theme.current.typography.body).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: self.forget) { Image(nsImage: ChatIcons.symbol("trash")).renderingMode(.template) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Forget This")
                .help("Make them forget this")
        }
        .frame(maxWidth: .infinity)
    }

    func forget() { self.store.request(.forgetFact(self.item.id)) }
}

/// A photo (or a video's mark) and its date; a click opens it, its menu brings its look back to the chat.
@Component
public final class AlbumThumb: SingleChildElement {
    @Bindable let item: AlbumEntryItem
    let store: CharactersStore

    public init(store: CharactersStore, item: AlbumEntryItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.open) {
            VStack(spacing: 4) {
                ZStack {
                    if self.item.hasImage {
                        Image(nsImage: self.item.image).resizable().scaledToFill().frame(width: 110, height: 110)
                    } else {
                        Image(nsImage: ChatIcons.symbol("film", size: 20)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    }
                }
                .frame(width: 110, height: 110)
                .background(.fill)
                .clipShape(.rect(cornerRadius: Theme.current.radii.md))
                Text(self.item.date).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo from " + self.item.date)
        .help(self.item.reusable ? "Open it; right-click to bring this place and outfit back in your chat" : "Open it")
        .contextMenu(self.menuItems)
    }

    func open() { self.store.request(.openAlbumItem(self.item.id)) }

    func menuItems() -> [UIElement] {
        let store = self.store, id = self.item.id
        var out: [UIElement] = [MenuItem("Open") { store.request(.openAlbumItem(id)) }]
        if self.item.reusable { out.append(MenuItem("Use This Look Again") { store.request(.reuseAlbumItem(id)) }) }
        return out
    }
}
