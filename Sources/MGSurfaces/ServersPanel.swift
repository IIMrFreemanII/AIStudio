import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The sidebar's Servers panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): This Mac and
/// the Macs running `aistudio-cli serve` (a tab's run target), the GPU servers, and the editor that adds or changes
/// one. The app's bridge keeps `ServersModel` and the rows' items; the buttons and menus ask main through the store.
/// The GPU servers' language models stay SwiftUI (ChatKit's section) on a tab of their own until ChatKit moves.
@Component
public final class ServersPanel: SingleChildElement {
    @Bindable let model: ServersModel
    let store: ServersStore
    /// One row per list: each list, a component of its own, is built in a list's row closure.
    @State var macList: [ModelsRowID] = [ModelsRowID("mac")]
    @State var gpuList: [ModelsRowID] = [ModelsRowID("gpu")]

    public init(store: ServersStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Servers").font(Theme.current.typography.headline)
                Spacer()
                Button(action: { self.store.request(.refreshAll) }) { Image(icon: .refresh) }
                    .buttonStyle(.borderless)
                    .disabled(self.model.refreshing)
                    .help(self.model.refreshing ? "Checking the servers…" : "Check every server")
                Button(action: { self.store.request(.add) }) { Image(icon: .plus) }
                    .buttonStyle(.borderless)
                    .help("Add a server")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    VList(alignment: .leading, spacing: 0, items: self.macList) { _ in
                        ServersRows(store: self.store, list: .mac)
                    }
                    if !self.model.hasMacServers {
                        Text("Add a Mac running `aistudio-cli serve` to run a tab's graphs there.")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 8)
                    }
                    Text("GPU Servers")
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel)
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                    VList(alignment: .leading, spacing: 0, items: self.gpuList) { _ in
                        ServersRows(store: self.store, list: .gpu)
                    }
                    if !self.model.hasGPUServers {
                        Text("Add a GPU server (Modal, or a GPU box) for the Cloud GPU nodes: Wan 2.2 video and FLUX.1 dev on NVIDIA, billed per second on Modal. See docs/remote-server.md.")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.editorShown) { ServerEditorSheet(store: self.store) }
        // The panel is a narrow sidebar: the editor is a sheet on the app's window, as it was in SwiftUI.
        .presentationWindow(.attached)
    }
}

/// One of the panel's lists: a row per server, refreshed from the store by hand (a list over a store's array).
@Component
public final class ServersRows: SingleChildElement {
    let store: ServersStore
    let list: ServersList
    @State var rows: [ModelsRowID] = []

    public init(store: ServersStore, list: ServersList) {
        self.store = store
        self.list = list
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 10, items: self.rows) { row in
            ServersRow(store: self.store, item: self.store.item(row.id) ?? ServerItem(id: row.id))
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
    }
}

/// A server: whether the active tab runs there, its name and status, its address, what it reported or why it is
/// offline, a warning for plain http to a public address, and its menu. A click on a Mac row runs the tab there.
@Component
public final class ServersRow: SingleChildElement {
    @Bindable let item: ServerItem
    let store: ServersStore

    public init(store: ServersStore, item: ServerItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            if self.item.gpu {
                Image(icon: .nodes).foregroundColor(.secondaryLabel).frame(width: 14, height: 14)
            } else if self.item.isTarget {
                Image(icon: .checkmark).foregroundColor(.accent).frame(width: 14, height: 14).help("This tab runs here")
            } else {
                EmptyElement()
                    .frame(width: 12, height: 12)
                    .border(.secondaryLabel, width: 1.5, in: .circle)
                    .padding(1)
                    .help("Click to run this tab here")
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 3) {
                    Text(self.item.name).font(Theme.current.typography.callout).lineLimit(1)
                    if self.item.status != "none" {
                        EmptyElement()
                            .frame(width: 8, height: 8)
                            .background(ServersRow.dotColor(self.item.status), in: .circle)
                            .padding(3)
                            .help(ServersRow.dotHelp(self.item.status))
                    }
                }
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !self.item.info.isEmpty {
                    Text(self.item.info).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if !self.item.gpuSummary.isEmpty {
                    Button(action: { self.item.tasksOpen.toggle() }) {
                        HStack(spacing: 4) {
                            if self.item.tasksOpen {
                                Image(icon: .chevronDown).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                            } else {
                                Image(icon: .chevronRight).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                            }
                            Text(self.item.gpuSummary)
                                .font(Theme.current.typography.footnote)
                                .foregroundColor(.secondaryLabel)
                        }
                    }
                    .buttonStyle(.borderless)
                    .help(self.item.tasksOpen ? "Hide the functions" : "Show the functions, their GPUs and prices")
                    if self.item.tasksOpen {
                        Text(self.item.gpuTasks).font(Theme.current.typography.footnote).padding(.leading, 14)
                        Text(self.item.gpuRunner)
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(.leading, 14)
                    }
                }
                if !self.item.failure.isEmpty {
                    Text(self.item.failure).font(Theme.current.typography.footnote).foregroundColor(.destructive)
                }
                if self.item.insecure {
                    Text("Plain http to a public address: the token is sent unencrypted. Use Tailscale, an SSH tunnel or https.")
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.warning)
                }
            }
            Spacer()
        }
        .padding(8)
        .background(self.item.isTarget ? .selectionInactive : .clear, in: .rect(cornerRadius: Theme.current.radii.md))
        .onTapGesture { self.tapped() }
        .contextMenu { return self.menuEntries() }
    }

    /// The status dot's colour: checking, online, offline, not checked.
    static func dotColor(_ status: String) -> float4 {
        switch status {
        case "checking": .warning
        case "online": .success
        case "offline": .destructive
        default: .secondaryLabel
        }
    }

    static func dotHelp(_ status: String) -> String {
        switch status {
        case "checking": "Checking…"
        case "online": "Online"
        case "offline": "Offline"
        default: "Not checked"
        }
    }

    /// A click on a Mac row (This Mac included) runs the active tab there; a GPU server's nodes pick it instead.
    func tapped() {
        if !self.item.gpu { self.store.request(.target(self.item.id)) }
    }

    /// The row's menu, made each time it opens. This Mac's only runs the tab here.
    func menuEntries() -> [UIElement] {
        let store = self.store
        let id = self.item.id
        guard self.item.status != "none" else { return [MenuItem("Run This Tab Here") { store.request(.target(id)) }] }
        let checking = self.item.status == "checking"
        var out: [UIElement] = []
        if !self.item.gpu {
            out.append(MenuItem("Run This Tab Here") { store.request(.target(id)) })
        }
        out.append(MenuItem(checking ? "Checking…" : "Check Connection", disabled: checking) { store.request(.check(id)) })
        if !self.item.gpu {
            out.append(MenuItem("Open Dashboard", disabled: !self.item.hasDashboard) { store.request(.dashboard(id)) })
        }
        out.append(MenuItem("Edit…") { store.request(.edit(id)) })
        out.append(MenuSeparator())
        out.append(MenuItem("Remove", role: .destructive) { store.request(.remove(id)) })
        return out
    }
}

/// Adds or changes a server: its kind (new ones only), name, URL and token, with a connection test.
@Component
public final class ServerEditorSheet: SingleChildElement {
    @Bindable let model: ServersModel
    let store: ServersStore

    public init(store: ServersStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.editorIsNew ? "Add Server" : "Edit Server").font(Theme.current.typography.headline)
            if self.model.editorIsNew {
                Picker("Kind", selection: $model.editorKind) {
                    Text("Mac server").tag("aistudio")
                    Text("GPU server").tag("gpu")
                }
                .pickerStyle(.segmented)
                Text(self.model.editorKind == "gpu"
                     ? "Runs the Cloud GPU nodes (Wan 2.2, FLUX.1 dev) on NVIDIA: on Modal, billed per second, or on a GPU box."
                     : "Another Mac running `aistudio-cli serve`: a tab's whole graph runs there.")
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
            }
            Form {
                Section {
                    TextField("Name", text: $model.editorName,
                              prompt: self.model.editorKind == "gpu" ? "Modal" : "Studio Mac")
                    TextField("URL", text: $model.editorURL,
                              prompt: self.model.editorKind == "gpu" ? "https://you--aistudio-gpu-api.modal.run"
                                  : "https://studio.tail1234.ts.net")
                    SecureField("Token", text: $model.editorToken,
                                prompt: !self.model.editorIsNew ? "unchanged"
                                    : self.model.editorKind == "gpu" ? "wk-….ws-… (Modal proxy token)" : "from aistudio-cli serve")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if self.model.editorInsecure {
                Text("This is plain http to a public address: anyone on the path can read the token. Prefer Tailscale, an SSH tunnel (http://127.0.0.1:…), or https.")
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.warning)
            }
            if !self.model.editorResult.isEmpty {
                Text(self.model.editorResult)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(self.model.editorOK ? .success : .destructive)
            }
            HStack(spacing: 8) {
                Button("Test") { self.store.request(.test) }
                    .buttonStyle(.bordered)
                    .disabled(!self.model.editorURLValid || self.model.editorTesting)
                if self.model.editorTesting {
                    Text("Testing…").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                }
                Spacer()
                Button("Cancel") { self.model.editorShown = false }.buttonStyle(.bordered)
                Button("Save") { self.store.request(.save) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.editorURLValid || (self.model.editorIsNew && self.model.editorToken.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
