import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The sidebar's Assets panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): Input, the
/// files workflows use (copied into the library's input folder), and Output, everything generated. Files drag onto
/// the graph editor as their URL (an AppKit drag once the pointer leaves the panel), and Finder drops files into
/// Input. The app's bridge keeps `AssetsModel` and the files' items; the buttons, clicks and menus ask main through
/// the store.
@Component
public final class AssetsPanel: SingleChildElement {
    @Bindable let model: AssetsModel
    let store: AssetsStore
    @State var inputList: [ModelsRowID] = [ModelsRowID("input")]
    @State var outputList: [ModelsRowID] = [ModelsRowID("output")]
    @State var dropTargeted: Bool = false

    public init(store: AssetsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Assets").font(Theme.current.typography.headline)
                Spacer()
                if self.model.tab == "input" {
                    Button(action: { self.store.request(.importFiles) }) { Image(icon: .plus) }
                        .buttonStyle(.borderless)
                        .help("Import files into the input folder")
                    Button(action: { self.store.request(.openInputFolder) }) { Image(icon: .folder) }
                        .buttonStyle(.borderless)
                        .help("Open the input folder in Finder")
                    Button(action: { self.store.request(.refreshInput) }) { Image(icon: .refresh) }
                        .buttonStyle(.borderless)
                        .help("Refresh the input folder")
                } else {
                    Button(action: { self.store.request(.openOutputFolder) }) { Image(icon: .folder) }
                        .buttonStyle(.borderless)
                        .help("Open the output folder in Finder")
                    Button(action: { self.store.request(.refreshOutput) }) { Image(icon: .refresh) }
                        .buttonStyle(.borderless)
                        .help("Refresh the results")
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            Picker("", selection: $model.tab) {
                Text("Input").tag("input")
                Text("Output").tag("output")
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Assets tab")
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if self.model.tab == "input" {
                HStack(spacing: 6) {
                    TextField("", text: $model.inputQuery, prompt: "Search files")
                        .leadingIcon(.magnifier)
                        .frame(maxWidth: .infinity)
                    Picker("", selection: $model.inputFilter) {
                        Text("All").tag("all")
                        Text("Images").tag("image")
                        Text("Masks").tag("mask")
                        Text("Videos").tag("video")
                        Text("Sounds").tag("audio")
                        Text("3D Models").tag("model3d")
                    }
                    .accessibilityLabel("Kind")
                    .frame(width: 104)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if self.model.inputEmpty {
                            Text("Drop images, videos or sounds here, or click Import. They are copied into " + self.model.inputFolder + ", and Load nodes refer to them by name.")
                                .font(Theme.current.typography.callout)
                                .foregroundColor(.secondaryLabel)
                                .multilineTextAlignment(.center)
                                .padding(24)
                        }
                        VList(alignment: .leading, spacing: 0, items: self.inputList) { _ in
                            AssetGrid(store: self.store, list: .input)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .border(self.dropTargeted ? .accent : .clear, width: 2, in: .rect(cornerRadius: 10))
                .dropDestination(for: ExternalItem.self) { items, _ in
                    self.dropped(items)
                } isTargeted: { over in
                    self.dropTargeted = over
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("", text: $model.outputQuery, prompt: "Search prompts")
                            .leadingIcon(.magnifier)
                            .frame(maxWidth: .infinity)
                        ToggleChip("Grid", isOn: $model.gridLayout)
                    }
                    HStack(spacing: 6) {
                        Menu(self.model.workflow.isEmpty ? "All workflows" : self.model.workflow, items: self.workflowEntries)
                            .help("Show one workflow's results")
                        Spacer()
                        ToggleChip("Favorites", isOn: $model.favoritesOnly)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if self.model.outputEmpty {
                            Text("Generated images, videos and sounds appear here.")
                                .font(Theme.current.typography.callout)
                                .foregroundColor(.secondaryLabel)
                                .padding(.horizontal, 6)
                        } else if self.model.outputNoMatch {
                            Text(self.model.favoritesOnly ? "No favorites match." : "Nothing matches.")
                                .font(Theme.current.typography.callout)
                                .foregroundColor(.secondaryLabel)
                                .padding(.horizontal, 6)
                        }
                        VList(alignment: .leading, spacing: 0, items: self.outputList) { _ in
                            OutputContent(store: self.store)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.renameShown) { AssetRenameSheet(store: self.store) }
        .presentationWindow(.attached)
    }

    /// Files dropped from Finder: copied into the input folder.
    func dropped(_ items: [ExternalItem]) -> Bool {
        let urls = items.compactMap { item -> URL? in
            if case .file(let url) = item { return url }
            return nil
        }
        guard !urls.isEmpty else { return false }
        self.store.request(.importURLs(urls))
        return true
    }

    /// The Output list's workflow menu: all of them, or one.
    func workflowEntries() -> [UIElement] {
        let store = self.store
        let current = self.model.workflow
        var out: [UIElement] = [MenuItem("All workflows", checked: current.isEmpty) { store.request(.setWorkflow("")) }]
        let names = store.workflowNames
        if !names.isEmpty { out.append(MenuSeparator()) }
        for name in names {
            out.append(MenuItem(name, checked: current == name) { store.request(.setWorkflow(name)) })
        }
        return out
    }
}

/// The Output tab's results: a list, or a grid.
@Component
public final class OutputContent: SingleChildElement {
    @Bindable let model: AssetsModel
    let store: AssetsStore
    @State var gridList: [ModelsRowID] = [ModelsRowID("grid")]
    @State var rowsList: [ModelsRowID] = [ModelsRowID("rows")]

    public init(store: AssetsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        if self.model.gridLayout {
            VList(alignment: .leading, spacing: 0, items: self.gridList) { _ in
                AssetGrid(store: self.store, list: .output)
            }
        } else {
            VList(alignment: .leading, spacing: 0, items: self.rowsList) { _ in
                OutputRows(store: self.store)
            }
        }
    }
}

/// A tab's files as a grid: rows of as many cells as fit, built only near what shows.
@Component
public final class AssetGrid: SingleChildElement {
    let store: AssetsStore
    let list: AssetsList
    @State var rows: [ModelsRowID] = []

    public init(store: AssetsStore, list: AssetsList) {
        self.store = store
        self.list = list
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        LazyVStack(alignment: .leading, spacing: AssetGrid.spacing(self.list), items: self.rows) { row in
            AssetGridRow(store: self.store, list: self.list, row: row.id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Float.self, of: { $0.size.x }) { width in
            self.store.setWidth(self.list, width)
        }
    }

    static func spacing(_ list: AssetsList) -> Float {
        list == .input ? AssetsStore.inputSpacing : AssetsStore.outputSpacing
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes(self.list).remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// One row of a grid; which files follows the search and filters.
@Component
public final class AssetGridRow: SingleChildElement {
    let store: AssetsStore
    let list: AssetsList
    let row: String
    @State var cells: [ModelsRowID] = []

    public init(store: AssetsStore, list: AssetsList, row: String) {
        self.store = store
        self.list = list
        self.row = row
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: AssetGrid.spacing(self.list), items: self.cells) { cell in
            AssetThumbCell(store: self.store, list: self.list, item: self.store.item(cell.id) ?? AssetCell(id: cell.id))
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes(self.list).remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let cells = self.store.row(self.list, self.row)
        if cells != self.cells { self.cells = cells }
    }
}

/// A file in a grid: its thumbnail (the picture, a video's first frame with a play badge, a sound's waveform, a mask
/// on black), and an input file's name under it. A click shows it in the results pane, a double click in the viewer,
/// ⌘-click compares a result with the one shown; it drags onto the graph editor.
@Component
public final class AssetThumbCell: SingleChildElement {
    @Bindable let item: AssetCell
    let store: AssetsStore
    let list: AssetsList

    public init(store: AssetsStore, list: AssetsList, item: AssetCell) {
        self.item = item
        self.store = store
        self.list = list
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .bottomLeading) {
                EmptyElement()
                    .frame(width: AssetThumbCell.side(self.list), height: AssetThumbCell.side(self.list))
                    .background(AssetThumbCell.backdrop(self.item.kind), in: .rect(cornerRadius: Theme.current.radii.md))
                if self.item.hasThumbnail {
                    Image(nsImage: self.item.thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: self.item.kind == "mask" ? .fit : .fill)
                        .frame(width: AssetThumbCell.side(self.list), height: AssetThumbCell.side(self.list))
                        .cornerRadius(Theme.current.radii.md)
                } else if self.item.kind == "audio" {
                    Waveform(peaks: self.item.peaks)
                        .frame(width: AssetThumbCell.side(self.list) - 12, height: AssetThumbCell.side(self.list) - 12)
                        .padding(6)
                } else if self.item.kind == "model3d" {
                    Image(icon: .layers)
                        .foregroundColor(.tertiaryLabel)
                        .frame(width: 22, height: 22)
                        .frame(width: AssetThumbCell.side(self.list), height: AssetThumbCell.side(self.list))
                }
                if self.item.kind == "video" {
                    Image(icon: .play)
                        .foregroundColor(.white)  // design: the play glyph on the dark badge over a video frame
                        .frame(width: 8, height: 8)
                        .padding(3)
                        .background(AssetThumbCell.badge, in: .circle)
                        .padding(4)
                }
            }
            .frame(width: AssetThumbCell.side(self.list), height: AssetThumbCell.side(self.list))
            .border(AssetThumbCell.edge(self.item.selected, self.item.compared),
                    width: self.item.selected || self.item.compared ? 2 : 0.5,
                    in: .rect(cornerRadius: Theme.current.radii.md))
            if self.list == .input {
                Text(self.item.title)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: AssetThumbCell.side(self.list))
            }
        }
        .draggable(URL(fileURLWithPath: self.item.id))
        .onTap { input in self.tapped(input) }
        .help(AssetThumbCell.help(self.list, self.item.title))
        .contextMenu(self.menuEntries)
    }

    static func side(_ list: AssetsList) -> Float {
        list == .input ? AssetsStore.inputCell : AssetsStore.outputCell
    }

    /// A mask is white on black, as it is painted; anything else sits on the fill.
    static func backdrop(_ kind: String) -> float4 {
        kind == "mask" ? float4(0, 0, 0, 1) : .fill  // design: a mask is drawn on black, as painted
    }

    /// The play badge's disc, dark over any picture.
    static let badge = float4(0, 0, 0, 0.55)  // design: a badge over a video frame of any colour

    static func edge(_ selected: Bool, _ compared: Bool) -> float4 {
        selected ? .accent : compared ? .warning : .separator
    }

    static func help(_ list: AssetsList, _ title: String) -> String {
        list == .input ? "\(title) — drag onto the graph for a Load node, or onto a Load node to use it there" : title
    }

    func tapped(_ input: Input) {
        let id = self.item.id
        if self.list == .input {
            self.store.request(.showInput(id, viewer: input.clickCount >= 2))
        } else {
            self.store.request(.showOutput(id, viewer: input.clickCount >= 2, compare: input.commandPressed))
        }
    }

    func menuEntries() -> [UIElement] {
        self.list == .input ? AssetThumbCell.inputMenu(self.store, self.item) : AssetThumbCell.outputMenu(self.store, self.item)
    }

    /// An input file's menu.
    static func inputMenu(_ store: AssetsStore, _ item: AssetCell) -> [UIElement] {
        let id = item.id
        var out: [UIElement] = [MenuItem(item.loadTitle) { store.request(.addToWorkflow(id)) }]
        if item.canReference { out.append(MenuItem("Use as Reference Image") { store.request(.useAsReference(id)) }) }
        if item.canFirstFrame { out.append(MenuItem("Use as First Frame") { store.request(.useAsFirstFrame(id)) }) }
        out += [
            MenuSeparator(),
            MenuItem("Rename…") { store.request(.rename(id)) },
            MenuItem("Reveal in Finder") { store.request(.revealInput(id)) },
            MenuItem("Move to Trash", role: .destructive) { store.request(.trashInput(id)) },
        ]
        return out
    }

    /// A result's menu.
    static func outputMenu(_ store: AssetsStore, _ item: AssetCell) -> [UIElement] {
        let id = item.id
        return [
            MenuItem("Show in Results") { store.request(.showOutput(id, viewer: false, compare: false)) },
            MenuItem("Open in Viewer") { store.request(.showOutput(id, viewer: true, compare: false)) },
            MenuItem("Compare with Shown Image", disabled: !item.canCompare) {
                store.request(.showOutput(id, viewer: false, compare: true))
            },
            MenuItem("Restore Graph as New Workflow") { store.request(.restoreGraph(id)) },
            MenuItem("Copy to Assets › Input") { store.request(.copyToInput(id)) },
            MenuItem(item.favorite ? "Remove from Favorites" : "Add to Favorites") { store.request(.toggleFavorite(id)) },
            MenuSeparator(),
            MenuItem("Reveal in Finder") { store.request(.revealOutput(id)) },
            MenuItem("Move to Trash", role: .destructive) { store.request(.trashOutput(id)) },
        ]
    }

    /// In view: its thumbnail, once.
    public override func onMount(_ context: UIContext) {
        if !self.item.hasThumbnail { self.store.request(.thumbnail(self.item.id)) }
    }
}

/// The Output tab's results as a list, built only near what shows.
@Component
public final class OutputRows: SingleChildElement {
    let store: AssetsStore
    @State var rows: [ModelsRowID] = []

    public init(store: AssetsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        LazyVStack(alignment: .leading, spacing: 2, items: self.rows) { row in
            OutputRow(store: self.store, item: self.store.item(row.id) ?? AssetCell(id: row.id))
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(.output).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes(.output).remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.cells(.output)
        if rows != self.rows { self.rows = rows }
    }
}

/// A result in the list: its thumbnail, prompt, and workflow and age; a star when it is a favorite, B when it is
/// compared with the one shown.
@Component
public final class OutputRow: SingleChildElement {
    @Bindable let item: AssetCell
    let store: AssetsStore

    public init(store: AssetsStore, item: AssetCell) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                EmptyElement()
                    .frame(width: 52, height: 52)
                    .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                if self.item.hasThumbnail {
                    Image(nsImage: self.item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .cornerRadius(Theme.current.radii.md)
                } else if self.item.kind == "audio" {
                    Waveform(peaks: self.item.peaks).frame(width: 40, height: 40).padding(6)
                } else if self.item.kind == "model3d" {
                    Image(icon: .layers)
                        .foregroundColor(.tertiaryLabel)
                        .frame(width: 18, height: 18)
                        .frame(width: 52, height: 52)
                }
                if self.item.kind == "video" {
                    Image(icon: .play)
                        .foregroundColor(.white)  // design: the play glyph on the dark badge over a video frame
                        .frame(width: 8, height: 8)
                        .padding(3)
                        .background(AssetThumbCell.badge, in: .circle)
                        .padding(4)
                }
            }
            .frame(width: 52, height: 52)
            .border(AssetThumbCell.edge(self.item.selected, self.item.compared),
                    width: self.item.selected || self.item.compared ? 2 : 0.5,
                    in: .rect(cornerRadius: Theme.current.radii.md))
            VStack(alignment: .leading, spacing: 2) {
                Text(self.item.title).font(Theme.current.typography.callout).lineLimit(2)
                HStack(spacing: 4) {
                    if self.item.favorite {
                        Text("★").foregroundColor(.hue(.yellow))
                    }
                    if self.item.compared {
                        Text("B").bold().foregroundColor(.accent)
                    }
                    Text(self.item.detail).lineLimit(1)
                }
                .font(Theme.current.typography.footnote)
                .foregroundColor(.secondaryLabel)
            }
            Spacer()
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(self.item.selected ? .selectionInactive : .clear, in: .rect(cornerRadius: Theme.current.radii.md))
        .draggable(URL(fileURLWithPath: self.item.id))
        .onTap { input in self.tapped(input) }
        .contextMenu(self.menuEntries)
    }

    func tapped(_ input: Input) {
        self.store.request(.showOutput(self.item.id, viewer: input.clickCount >= 2, compare: input.commandPressed))
    }

    func menuEntries() -> [UIElement] { AssetThumbCell.outputMenu(self.store, self.item) }

    public override func onMount(_ context: UIContext) {
        if !self.item.hasThumbnail { self.store.request(.thumbnail(self.item.id)) }
    }
}

/// Renames an input file: its new name, without the extension.
@Component
public final class AssetRenameSheet: SingleChildElement {
    @Bindable let model: AssetsModel
    let store: AssetsStore

    public init(store: AssetsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.renameTitle).font(Theme.current.typography.headline)
            TextField("", text: $model.renameDraft, prompt: "Name")
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.model.renameShown = false }.buttonStyle(.bordered)
                Button("Rename") { self.store.request(.confirmRename) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.renameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
