import AppKit
import MetalGraphicsLib
import ReactiveUI

/// The Models window, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): the catalog's
/// downloads, models from links, LoRAs, folders added by hand, and the Hugging Face token and Civitai key, in the
/// library's `Form`. The app's bridge keeps `ModelsModel` and the lists' items; the buttons ask main through the store.
/// The Add from Link and Add File sheets stay SwiftUI (the main window's LoRA picker shows them too) until that window
/// moves; the download and rename sheets and the Trash dialog are here.
@Component
public final class ModelsPanel: SingleChildElement {
    @Bindable let model: ModelsModel
    let store: ModelsStore
    /// One row per list: each list, a component of its own, is built in a list's row closure.
    @State var catalogList: [ModelsRowID] = [ModelsRowID("catalog")]
    @State var linkModelsList: [ModelsRowID] = [ModelsRowID("linkModels")]
    @State var lorasList: [ModelsRowID] = [ModelsRowID("loras")]
    @State var foldersList: [ModelsRowID] = [ModelsRowID("folders")]

    public init(store: ModelsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Form {
            Section {
                VList(alignment: .leading, spacing: 0, items: self.catalogList) { _ in
                    ModelsRows(store: self.store, list: .catalog)
                }
                Button("Open Models Folder") { self.store.request(.openModelsFolder) }.buttonStyle(.bordered)
            } header: {
                Text("Available Models")
            } footer: {
                Text("Downloads go to " + self.model.modelsDirectory + " and resume if interrupted. Each model has its own license; you accept it before downloading.")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.linkModelsList) { _ in
                    ModelsRows(store: self.store, list: .linkModels)
                }
                Button("Add Model from Link…") { self.store.request(.addFromLink("model")) }.buttonStyle(.bordered)
            } header: {
                Text("Models from Links")
            } footer: {
                Text("On this Mac a fine-tune is converted to 8-bit next to its base model, which must be installed first; SDXL and Chroma fine-tunes run only on a GPU server. A GPU server downloads and converts it itself (a few minutes of CPU time; 7–24 GB on its models Volume).")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.lorasList) { _ in
                    ModelsRows(store: self.store, list: .loras)
                }
                HStack(spacing: 8) {
                    Button("Add LoRA from Link…") { self.store.request(.addFromLink("lora")) }.buttonStyle(.bordered)
                    Button("Add LoRA File…") { self.store.request(.addFile) }.buttonStyle(.bordered)
                }
            } header: {
                Text("LoRAs")
            } footer: {
                Text("On this Mac they're kept in " + self.model.loraFolder + ". Most Civitai files need your API key (below); a GPU server uses its own (the civitai Modal secret).")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.foldersList) { _ in
                    ModelsRows(store: self.store, list: .folders)
                }
                Button("Add Model Folder…") { self.store.request(.addFolder) }.buttonStyle(.bordered)
            } header: {
                Text("Model Folders Added by Hand")
            } footer: {
                Text("Use a model you downloaded yourself: add its folder (diffusers layout with model_index.json, or an aistudio.json manifest).")
            }

            Section {
                LabeledContent("Token", value: self.model.hfTokenSaved ? "Saved" : "Not saved")
                SecureField("Hugging Face token", text: $model.hfTokenDraft, prompt: "hf_…")
                HStack(spacing: 8) {
                    Button("Save Token") { self.store.request(.saveHFToken) }
                        .buttonStyle(.bordered)
                        .disabled(self.model.hfTokenDraft.isEmpty)
                    if self.model.hfTokenSaved {
                        Button("Remove Token") { self.store.request(.removeHFToken) }.buttonStyle(.bordered)
                    }
                }
            } header: {
                Text("Hugging Face Token")
            } footer: {
                Text("Only needed for gated models (marked Gated) and gated LoRA links. Create a read token on huggingface.co and accept the model's terms on its page first.")
            }

            Section {
                LabeledContent("API key", value: self.model.civitaiSaved ? "Saved" : "Not saved")
                SecureField("Civitai API key", text: $model.civitaiDraft, prompt: "Civitai API key")
                HStack(spacing: 8) {
                    Button("Save Key") { self.store.request(.saveCivitaiKey) }
                        .buttonStyle(.bordered)
                        .disabled(self.model.civitaiDraft.isEmpty)
                    if self.model.civitaiSaved {
                        Button("Remove Key") { self.store.request(.removeCivitaiKey) }.buttonStyle(.bordered)
                    }
                }
            } header: {
                Text("Civitai API Key")
            } footer: {
                Text("For LoRA links from Civitai on this Mac: most files only download with a key. Create one on civitai.com › Account settings › API Keys. Cloud GPU nodes use the server's own key (the civitai Modal secret).")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.downloadShown) { DownloadSheet(store: self.store) }
        .sheet(isPresented: $model.renameShown) { RenameSheet(store: self.store) }
        .confirmationDialog(self.model.trashTitle, isPresented: $model.trashShown) {
            Button("Move to Trash", role: .destructive) { self.store.request(.confirmTrash) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(self.model.trashMessage)
        }
    }
}

/// One of the window's lists: a row per item, refreshed from the store by hand (a list over a store's array).
@Component
public final class ModelsRows: SingleChildElement {
    let store: ModelsStore
    let list: ModelsList
    @State var rows: [ModelsRowID] = []
    @State var empty: Bool = true

    public init(store: ModelsStore, list: ModelsList) {
        self.store = store
        self.list = list
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            if self.empty {
                Text(ModelsRows.emptyText(self.list))
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
            }
            VList(alignment: .leading, spacing: 10, items: self.rows) { row in
                ModelsRows.row(self.store, self.list, row.id)
            }
        }
    }

    /// What an empty list says.
    static func emptyText(_ list: ModelsList) -> String {
        switch list {
        case .catalog: ""
        case .linkModels:
            "Add a FLUX.1 dev fine-tune from a Civitai checkpoint page or a Hugging Face link. It installs on this Mac and/or your GPU server, next to FLUX.1 dev (reusing its text encoders and VAE); the Load Model menu and the cloud FLUX node's model menu pick it."
        case .loras:
            "Add LoRAs from a Civitai model page or a Hugging Face link, or from a file. Each can live on this Mac, on your GPU servers, or both; the LoRA nodes pick from this list."
        case .folders: "No folders yet."
        }
    }

    /// The row for an item of `list`.
    static func row(_ store: ModelsStore, _ list: ModelsList, _ id: String) -> UIElement {
        switch list {
        case .catalog: CatalogRow(store: store, item: store.catalogItem(id) ?? ModelsCatalogItem(id: id))
        case .linkModels, .loras:
            LibraryRow(store: store, item: store.libraryItem(id) ?? ModelsLibraryItem(id: id), lora: list == .loras)
        case .folders: FolderRow(store: store, item: store.folderItem(id) ?? ModelsFolderItem(path: id))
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
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
        let empty = rows.isEmpty && self.list != .catalog
        if empty != self.empty { self.empty = empty }
    }
}

/// A catalog entry: its kind, name, notes, size and license, the download's progress, and what can be done now.
@Component
public final class CatalogRow: SingleChildElement {
    @Bindable let item: ModelsCatalogItem
    let store: ModelsStore
    let icon: ThemeIcon

    public init(store: ModelsStore, item: ModelsCatalogItem) {
        self.item = item
        self.store = store
        self.icon = item.kind == "image" ? .photo : item.kind == "video" ? .play : .record
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 12) {
            Image(icon: self.icon).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(self.item.name).font(Theme.current.typography.headline)
                    if self.item.gated {
                        Text("Gated").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                }
                Text(self.item.notes).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                HStack(spacing: 6) {
                    Text(self.item.details).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Button(self.item.license) { self.store.request(.openLicense(self.item.id)) }
                        .buttonStyle(.borderless)
                        .font(Theme.current.typography.subheadline)
                        .help("Read the license")
                }
                if self.item.state == "downloading" {
                    ProgressView(value: self.item.progress)
                    Text(self.item.progressText).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if self.item.state == "failed" {
                    Text(self.item.failure)
                        .font(Theme.current.typography.subheadline)
                        .foregroundColor(.destructive)
                        .lineLimit(3)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                if self.item.state == "installed" && self.item.isImage {
                    Button("Use") { self.store.request(.use(self.item.id)) }.buttonStyle(.bordered)
                }
                if self.item.state == "installed" {
                    Button("Show in Finder") { self.store.request(.showInFinder(self.item.id)) }.buttonStyle(.bordered)
                    Button("Delete…") { self.store.request(.trash(self.item.id)) }.buttonStyle(.bordered)
                }
                if self.item.state == "downloading" {
                    Button("Stop") { self.store.request(.stop(self.item.id)) }.buttonStyle(.bordered)
                }
                if self.item.state == "checking" {
                    Text("Checking…").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                }
                if (self.item.state == "notInstalled" || self.item.state == "failed") && self.item.supported {
                    Button(self.item.resumable ? "Resume…" : "Download…") { self.store.request(.download(self.item.id)) }
                        .buttonStyle(.bordered)
                }
                if (self.item.state == "notInstalled" || self.item.state == "failed") && !self.item.supported {
                    Text("Coming later").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                }
            }
            .fixedSize()
        }
        .padding(.vertical, 4)
    }
}

/// A model from a link or a LoRA: thumbnail, title, family, size, where it is installed, trigger words, and its menu.
@Component
public final class LibraryRow: SingleChildElement {
    @Bindable let item: ModelsLibraryItem
    let store: ModelsStore
    let lora: Bool
    /// One row each: the thumbnail and the menu are built by hand.
    @State var thumbnailSlot: [ModelsRowID] = [ModelsRowID("thumbnail")]
    @State var menuSlot: [ModelsRowID] = [ModelsRowID("menu")]

    public init(store: ModelsStore, item: ModelsLibraryItem, lora: Bool) {
        self.item = item
        self.store = store
        self.lora = lora
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 12) {
            VList(alignment: .leading, spacing: 0, items: self.thumbnailSlot) { _ in
                LibraryRow.thumbnail(self.item.thumbnail, lora: self.lora)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(self.item.title).font(Theme.current.typography.headline).lineLimit(1)
                    Text(self.item.family).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Spacer()
                    Text(self.item.size).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                Text(self.item.places).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                if !self.item.triggerWords.isEmpty {
                    Text("Trigger: " + self.item.triggerWords)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel)
                        .lineLimit(1)
                }
            }
            VList(alignment: .leading, spacing: 0, items: self.menuSlot) { _ in
                LibraryRow.menu(self.store, self.item)
            }
        }
        .padding(.vertical, 4)
    }

    /// The thumbnail, or the kind's icon on a fill.
    static func thumbnail(_ path: String, lora: Bool) -> UIElement {
        let radius = Theme.current.radii.md
        if !path.isEmpty, let image = NSImage(contentsOfFile: path) {
            return Image(nsImage: image).resizable().scaledToFill().frame(width: 48, height: 48).cornerRadius(radius)
        }
        return Image(icon: lora ? .layers : .nodes).frame(width: 18, height: 18)
            .frame(width: 48, height: 48)
            .background(.fill)
            .cornerRadius(radius)
    }

    /// The item's menu: its entries as the bridge last worked them out, read when it opens.
    static func menu(_ store: ModelsStore, _ item: ModelsLibraryItem) -> UIElement {
        let id = item.id
        let make: () -> [UIElement] = { [weak item] in
            guard let item else { return [] }
            var out: [UIElement] = []
            let entries = item.menu
            let families = entries.filter { $0.kind == .family }
            for entry in entries {
                switch entry.kind {
                case .separator: out.append(MenuSeparator())
                case .family:
                    guard entry == families.first else { continue }
                    let familyItems: () -> [UIElement] = {
                        families.map { f in MenuItem(f.title, checked: f.checked) { store.requestLibrary(id, f.action) } }
                    }
                    out.append(Submenu("Family", items: familyItems))
                case .item:
                    out.append(MenuItem(entry.title, role: entry.destructive ? .destructive : nil, disabled: !entry.enabled) {
                        store.requestLibrary(id, entry.action)
                    })
                }
            }
            return out
        }
        return Menu("Actions", items: make).help("Rename, install, copy or remove")
    }
}

/// A folder added by hand: its name, what it was recognized as, Use for Images, Remove.
@Component
public final class FolderRow: SingleChildElement {
    @Bindable let item: ModelsFolderItem
    let store: ModelsStore

    public init(store: ModelsStore, item: ModelsFolderItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(self.item.name).font(Theme.current.typography.headline)
                Text(self.item.detail).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
            }
            Spacer()
            if self.item.usable {
                Button("Use for Images") { self.store.request(.useFolder(self.item.path)) }.buttonStyle(.bordered)
            }
            Button("Remove") { self.store.request(.removeFolder(self.item.path)) }
                .buttonStyle(.bordered)
                .help("Remove this folder from the list")
        }
    }
}

/// The download sheet: the real size, free space and licenses, and Download only once the licenses are accepted.
@Component
public final class DownloadSheet: SingleChildElement {
    @Bindable let model: ModelsModel
    let store: ModelsStore

    public init(store: ModelsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.downloadTitle).font(Theme.current.typography.headline)
            if self.model.downloadState == "ready" {
                Text(self.model.downloadFiles).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                LabeledContent("To download", value: self.model.downloadSize)
                LabeledContent("Free space", value: self.model.downloadFree)
                if !self.model.downloadFits {
                    Text("Not enough disk space.").foregroundColor(.destructive)
                }
                Toggle("I accept the license", isOn: $model.downloadAccepted)
                HStack(spacing: 6) {
                    Text(self.model.downloadLicenses).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Button("Read the License") { self.store.request(.openLicense(self.model.downloadID)) }
                        .buttonStyle(.borderless)
                }
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { self.model.downloadShown = false }.buttonStyle(.bordered)
                    Button("Download") { self.store.request(.startDownload) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.model.downloadAccepted || !self.model.downloadFits)
                }
            }
            if self.model.downloadState == "failed" {
                Text(self.model.downloadError).foregroundColor(.destructive).lineLimit(4)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Close") { self.model.downloadShown = false }.buttonStyle(.bordered)
                }
            }
            if self.model.downloadState == "checking" {
                Text("Checking the file list…").foregroundColor(.secondaryLabel)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { self.model.downloadShown = false }.buttonStyle(.bordered)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Renaming a library item.
@Component
public final class RenameSheet: SingleChildElement {
    @Bindable let model: ModelsModel
    let store: ModelsStore

    public init(store: ModelsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename").font(Theme.current.typography.headline)
            TextField("Name", text: $model.renameDraft, prompt: "Name")
                .onSubmit { self.store.request(.rename) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.model.renameShown = false }.buttonStyle(.bordered)
                Button("Rename") { self.store.request(.rename) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.renameDraft.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
