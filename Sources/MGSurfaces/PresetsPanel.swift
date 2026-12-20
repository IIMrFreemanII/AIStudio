import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The sidebar's Presets panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): every preset
/// by category, dimmed with a Get (or Add, for a GPU server) button while it can't run. The app's bridge keeps the
/// rows' items; the buttons ask main through the store.
@Component
public final class PresetsPanel: SingleChildElement {
    let store: PresetsStore
    /// One row: the list, a component of its own, is built in a list's row closure.
    @State var list: [ModelsRowID] = [ModelsRowID("presets")]

    public init(store: PresetsStore = .shared) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Presets").font(Theme.current.typography.headline)
                Spacer()
                // The body size: in the footnote's the button is under 12 points tall (the audit's least).
                Button("Gallery…") { self.store.request(.showGallery) }
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            Divider()
            ScrollView {
                VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                    PresetsRows(store: self.store)
                }
                .padding(.vertical, 6)
            }
            Divider()
            Button("Save Current Workflow as Preset…") { self.store.request(.showSave) }
                .buttonStyle(.borderless)
                .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The panel's rows, refreshed from the store by hand (a list over a store's array): a title per category, a row per
/// preset.
@Component
public final class PresetsRows: SingleChildElement {
    let store: PresetsStore
    @State var rows: [ModelsRowID] = []

    public init(store: PresetsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            PresetsRows.row(self.store, row.id)
        }
    }

    static func row(_ store: PresetsStore, _ id: String) -> UIElement {
        if id.hasPrefix("h:") { return SidebarTitle(PresetCategoryStyle.title(String(id.dropFirst(2)))) }
        return PresetRow(store: store, item: store.item(id) ?? PresetItem(id: id))
    }

    public override func onMount(_ context: UIContext) {
        self.store.panelChanges.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.panelChanges.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.panelRows
        if rows != self.rows { self.rows = rows }
    }
}

/// A preset in the panel: its badge, name and model; a click opens it in a new tab.
@Component
public final class PresetRow: SingleChildElement {
    @Bindable let item: PresetItem
    let store: PresetsStore

    public init(store: PresetsStore, item: PresetItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(height: 38, spacing: 8, action: self.tapped) {
            KindBadge(PresetCategoryStyle.letter(self.item.category), color: PresetRow.badgeColor(self.item.category, self.item.available))
            VStack(alignment: .leading, spacing: 1) {
                Text(self.item.name).lineLimit(1)
                Text(self.item.modelName)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
            }
            Spacer()
            if !self.item.available {
                Button(self.item.needsServer ? "Add" : "Get") { self.store.request(.getModel(self.item.id)) }
                    .buttonStyle(.bordered)
                    .font(Theme.current.typography.footnote)
                    .help(PresetRow.getHelp(self.item.needsServer, self.item.modelName))
            }
        }
        .opacity(self.item.available ? 1 : 0.55)
        .help(self.item.summary)
        .contextMenu(self.menuEntries)
    }

    static func badgeColor(_ category: String, _ available: Bool) -> float4 {
        .hue(available ? PresetCategoryStyle.hue(category) : .gray)
    }

    static func getHelp(_ needsServer: Bool, _ modelName: String) -> String {
        needsServer ? "Add a GPU server (Servers panel)" : "Get \(modelName) in the Models window"
    }

    /// A click opens the preset; one that can't run yet beeps (main does).
    func tapped() {
        self.store.request(.open(self.item.id))
    }

    /// Open, and Delete Preset for one of your own.
    func menuEntries() -> [UIElement] {
        let store = self.store
        let id = self.item.id
        var out: [UIElement] = [MenuItem("Open", disabled: !self.item.available) { store.request(.open(id)) }]
        if !self.item.isBuiltIn {
            out.append(MenuSeparator())
            out.append(MenuItem("Delete Preset", role: .destructive) { store.request(.delete(id)) })
        }
        return out
    }
}

// MARK: - The gallery and the sheet

/// The main window's MetalGraphics presentations, until the window itself moves (phase 4): the gallery and the Save
/// as Preset sheet, each in an AppKit sheet on the window. The tree is a point in the window, drawing nothing.
@Component
public final class PresetSheets: SingleChildElement {
    @Bindable let model: PresetsModel
    let store: PresetsStore

    public init(store: PresetsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        EmptyElement()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(isPresented: $model.galleryShown) { PresetGallery(store: self.store) }
            .sheet(isPresented: $model.saveShown) { SavePresetSheet(store: self.store) }
            .presentationWindow(.attached)
    }
}

/// File › New Workflow from Preset… (⌘N): every preset as a card, grouped by what it makes, with a search. Presets
/// that can't run yet are dimmed, with the button that gets what they lack.
@Component
public final class PresetGallery: SingleChildElement {
    @Bindable let model: PresetsModel
    let store: PresetsStore
    @State var list: [ModelsRowID] = [ModelsRowID("gallery")]

    public init(store: PresetsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("New Workflow").font(Theme.current.typography.title2)
                Spacer()
                // No label: the field is named by its prompt, as a search field is.
                TextField("", text: $model.query, prompt: "Search presets")
                    .leadingIcon(.magnifier)
                    .frame(width: 240)
            }
            .padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.noMatches {
                        Text("No presets match.")
                            .foregroundColor(.secondaryLabel)
                            .frame(maxWidth: .infinity)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                        GalleryRows(store: self.store)
                    }
                }
                .padding(18)
            }
            .background(.groupedBackground)
            Divider()
            HStack(spacing: 8) {
                Button("Blank Text to Image (⌘T)") { self.store.request(.blank) }.buttonStyle(.bordered)
                Button("Open Workflow…") { self.store.request(.openWorkflow) }.buttonStyle(.bordered)
                Spacer()
                Button("Cancel") { self.model.galleryShown = false }.buttonStyle(.bordered)
            }
            .padding(14)
        }
        .frame(width: 820, height: 640)
    }
}

/// The gallery's rows, refreshed from the store by hand: a category's title, or a row of cards.
@Component
public final class GalleryRows: SingleChildElement {
    let store: PresetsStore
    @State var rows: [ModelsRowID] = []

    public init(store: PresetsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            GalleryRows.row(self.store, row.id)
        }
    }

    static func row(_ store: PresetsStore, _ id: String) -> UIElement {
        guard id.hasPrefix("h:") else { return GalleryCardRow(store: store, row: id) }
        let category = String(id.dropFirst(2))
        return HStack(spacing: 8) {
            KindBadge(PresetCategoryStyle.letter(category), color: .hue(PresetCategoryStyle.hue(category)))
            Text(PresetCategoryStyle.title(category)).font(Theme.current.typography.headline)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    public override func onMount(_ context: UIContext) {
        self.store.galleryChanges.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.galleryChanges.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.galleryRows
        if rows != self.rows { self.rows = rows }
    }
}

/// Up to three cards side by side; which ones follows the search.
@Component
public final class GalleryCardRow: SingleChildElement {
    let store: PresetsStore
    let row: String
    @State var cards: [ModelsRowID] = []

    public init(store: PresetsStore, row: String) {
        self.store = store
        self.row = row
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: 12, items: self.cards) { card in
            PresetCard(store: self.store, item: self.store.item(card.id) ?? PresetItem(id: card.id))
        }
        .padding(.bottom, 12)
    }

    public override func onMount(_ context: UIContext) {
        self.store.galleryChanges.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.galleryChanges.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let cards = self.store.cards(self.row)
        if cards != self.cards { self.cards = cards }
    }
}

/// One preset in the gallery: its picture (a user preset's latest result, or its category's icon), name, model and
/// what it makes. A click opens it; one that can't run shows what gets it what it lacks.
@Component
public final class PresetCard: SingleChildElement {
    @Bindable let item: PresetItem
    let store: PresetsStore
    @State var hovered: Bool = false

    /// The card's width: SwiftUI's adaptive grid's largest column.
    static let width: Float = 230

    public init(store: PresetsStore, item: PresetItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                EmptyElement()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PresetCard.tint(self.item.category, self.item.available),
                                in: .rect(cornerRadius: Theme.current.radii.md))
                if self.item.hasThumbnail {
                    Image(nsImage: self.item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .cornerRadius(Theme.current.radii.md)
                } else {
                    Image(icon: PresetCard.icon(self.item.category))
                        .foregroundColor(PresetCard.iconColor(self.item.category, self.item.available))
                        .frame(width: 34, height: 34)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 104, maxHeight: 104)
            .clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(self.item.name).font(Theme.current.typography.headline).lineLimit(1)
                Text(self.item.modelName)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
                Text(self.item.summary)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .topLeading)
            }
            if !self.item.available {
                Button(self.item.missingLabel) { self.store.request(.getModel(self.item.id)) }
                    .buttonStyle(.bordered)
                    .font(Theme.current.typography.footnote)
            }
        }
        .padding(10)
        .frame(width: PresetCard.width)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(self.hovered && self.item.available ? .accent : .separator,
                width: self.hovered && self.item.available ? 2 : 0.5,
                in: .rect(cornerRadius: Theme.current.radii.lg))
        .opacity(self.item.available ? 1 : 0.6)
        .onHover { hovered, _ in self.hovered = hovered }
        .onTapGesture { self.tapped() }
        .help(PresetCard.help(self.item.available, self.item.summary, self.item.modelName))
    }

    static func tint(_ category: String, _ available: Bool) -> float4 {
        .hue(available ? PresetCategoryStyle.hue(category) : .gray, alpha: 0.14)
    }

    static func iconColor(_ category: String, _ available: Bool) -> float4 {
        available ? .hue(PresetCategoryStyle.hue(category)) : .secondaryLabel
    }

    /// The picture of a preset with none of its own: what its category makes.
    static func icon(_ category: String) -> ThemeIcon {
        switch category {
        case "image": .photo
        case "video": .play
        case "model3d": .layers
        default: .record
        }
    }

    static func help(_ available: Bool, _ summary: String, _ modelName: String) -> String {
        available ? summary : "Needs \(modelName) — get it in the Models window"
    }

    /// Opens it (main closes the gallery); one that can't run beeps.
    func tapped() {
        self.store.request(.open(self.item.id))
    }
}

/// File › Save as Preset…: name, category and a short description; the latest result becomes the card's picture.
@Component
public final class SavePresetSheet: SingleChildElement {
    @Bindable let model: PresetsModel
    let store: PresetsStore

    public init(store: PresetsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save as Preset").font(Theme.current.typography.headline)
            Form {
                Section {
                    TextField("Name", text: $model.saveName, prompt: "Name")
                    Picker("Category", selection: $model.saveCategory) {
                        Text("Image").tag("image")
                        Text("Video").tag("video")
                        Text("Sound").tag("sound")
                        Text("Music").tag("music")
                        Text("Speech").tag("speech")
                        Text("3D").tag("model3d")
                    }
                    TextField("Description", text: $model.saveSummary, prompt: "What it makes")
                } footer: {
                    Text("Saved to " + self.model.presetsFolder + ". Model folders and the output folder are stored by name, so the preset works on another Mac with the same models.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.model.saveShown = false }.buttonStyle(.bordered)
                Button("Save Preset") { self.store.request(.save) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.saveName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
