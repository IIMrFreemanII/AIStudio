import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The sidebar's Servers panel, whole (docs/metalgraphics-migration-plan.md, phase 5.3): with a GPU server saved, a
/// segmented switch between the servers (MGSurfaces' `ServersPanel`) and their language models; else the servers
/// alone.
@Component
public final class ServersTabsPanel: SingleChildElement {
    @Bindable let servers: ServersModel
    let store: LanguageModelsStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(servers: ServersStore = .shared, store: LanguageModelsStore = .shared) {
        self.servers = servers.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            if self.servers.hasGPUServers {
                Picker("", selection: $servers.tab) {
                    Text("Servers").tag("servers")
                    Text("Language Models").tag("languageModels")
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Servers tab")
                .frame(maxWidth: .infinity)
                .padding(8)
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.tabsPlaced)
                Divider()
            }
            if self.servers.hasGPUServers && self.servers.tab == "languageModels" {
                VList(spacing: 0, items: self.slot) { _ in LanguageModelsPanel(store: self.store) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VList(spacing: 0, items: self.slot) { _ in ServersPanel(store: .shared) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func tabsPlaced(_ frame: SIMD4<Float>) { self.servers.tabsFrame = frame }
}

/// The Language Models tab: the models on the GPU servers (and This Mac's, and Claude's), the installs in progress,
/// the Mac copies, and Add a Model from a Link. A click on a model chats with it; its menu starts, stops, configures,
/// copies or removes it. The app's bridge keeps the rows; everything asks main through the store.
@Component
public final class LanguageModelsPanel: SingleChildElement {
    @Bindable let model: LanguageModelsModel
    let store: LanguageModelsStore
    @State var slot: [ModelsRowID] = [ModelsRowID("rows")]

    public init(store: LanguageModelsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Language Models").font(Theme.current.typography.headline)
                Spacer()
                Button(action: { self.store.request(.add) }) { Image(icon: .plus) }
                    .buttonStyle(.borderless)
                    .disabled(!self.model.canAdd)
                    .accessibilityLabel("Add a model")
                    .help("Add a model from a Hugging Face link")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    VList(alignment: .leading, spacing: 2, items: self.slot) { _ in LanguageModelsRows(store: self.store) }
                    if self.model.hint {
                        Text("Add any model by its Hugging Face link (safetensors: full, FP8, AWQ or GPTQ). The server downloads it and picks the cheapest GPUs it fits on.")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The tab's rows, refreshed from the store by hand (a list over a store's array).
@Component
public final class LanguageModelsRows: SingleChildElement {
    let store: LanguageModelsStore
    @State var rows: [ModelsRowID] = []

    public init(store: LanguageModelsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 2, items: self.rows) { row in
            LanguageModelsRows.row(self.store, row.id)
        }
    }

    static func row(_ store: LanguageModelsStore, _ id: String) -> UIElement {
        let item = store.item(id) ?? LLMRowItem(id: id)
        switch item.kind {
        case "error": return LLMErrorRow(item: item)
        case "install": return LLMInstallRow(item: item)
        case "macCopy": return LLMMacCopyRow(store: store, item: item)
        default: return LLMModelRow(store: store, item: item)
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows
        if rows != self.rows { self.rows = rows }
    }
}

/// A server that didn't answer: its name and why.
@Component
public final class LLMErrorRow: SingleChildElement {
    @Bindable let item: LLMRowItem

    public init(item: LLMRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Text(self.item.title)
            .font(Theme.current.typography.footnote)
            .foregroundColor(.destructive)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

/// An install in progress: its name, its state ("12 of 60 GB", "Unpacking", "Failed"), a bar while it downloads, and
/// its error.
@Component
public final class LLMInstallRow: SingleChildElement {
    @Bindable let item: LLMRowItem

    public init(item: LLMRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(self.item.title).font(Theme.current.typography.callout).fontWeight(.medium).lineLimit(1)
                Spacer()
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(self.item.failed ? .destructive : .secondaryLabel)
                    .lineLimit(1)
            }
            if self.item.progress >= 0 {
                ProgressView(value: self.item.progress, total: 1).frame(maxWidth: .infinity)
            }
            if !self.item.error.isEmpty {
                Text(self.item.error).font(Theme.current.typography.footnote).foregroundColor(.destructive).lineLimit(3)
            }
        }
        .padding(8)
    }
}

/// A model: its name, its facts, its engine's state (or what an action is doing), and the last action that failed.
/// A click chats with it; its menu does the rest.
@Component
public final class LLMModelRow: SingleChildElement {
    @Bindable let item: LLMRowItem
    let store: LanguageModelsStore
    @State var hovered: Bool = false

    public init(store: LanguageModelsStore, item: LLMRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            Image(nsImage: ChatIcons.symbol("text.bubble")).renderingMode(.template).foregroundColor(.secondaryLabel)
                .frame(width: 14, height: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text(self.item.title).font(Theme.current.typography.callout).fontWeight(.medium).lineLimit(1)
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(3)
                if !self.item.busy.isEmpty {
                    HStack(spacing: 5) {
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(9)
                        Text(self.item.busy).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                } else if !self.item.subscription {
                    // The engine chip: a dot (a ring when cold, a spinner while it changes, green when ready, red when
                    // it failed), the state in words, the loading bar.
                    HStack(spacing: 6) {
                        if self.item.chipState == "ready" {
                            EmptyElement().frame(width: 7, height: 7).background(.success, in: .circle)
                        } else if self.item.chipState == "failed" {
                            EmptyElement().frame(width: 7, height: 7).background(.destructive, in: .circle)
                        } else if self.item.chipState == "cold" {
                            EmptyElement().frame(width: 7, height: 7).border(.secondaryLabel, width: 1.2, in: .circle)
                        } else {
                            AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(9)
                        }
                        Text(self.item.chipLabel)
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .monospacedDigit()
                            .lineLimit(1)
                        if self.item.chipProgress >= 0 {
                            ProgressView(value: self.item.chipProgress, total: 1).frame(width: 60)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(.fill, in: .capsule)
                    .help(self.item.chipHelp)
                }
                if !self.item.failure.isEmpty {
                    HStack(alignment: .top, spacing: 4) {
                        Text(self.item.failure).font(Theme.current.typography.footnote).foregroundColor(.destructive).lineLimit(4)
                        Button(action: self.dismissFailure) { Image(icon: .xmark).frame(width: 10, height: 10) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss")
                            .help("Dismiss")
                    }
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.failurePlaced)
                }
            }
            Spacer()
        }
        .padding(8)
        .background(self.hovered ? .hover : .clear, in: .rect(cornerRadius: Theme.current.radii.md))
        .contentShape(.rect)
        .onHover { hovered, _ in self.hovered = hovered }
        .onTapGesture { self.tapped() }
        .help(self.item.help)
        .contextMenu(self.menuEntries)
    }

    func failurePlaced(_ frame: SIMD4<Float>) { self.item.failureFrame = frame }

    func tapped() { self.store.request(.chat(self.item.id)) }
    func dismissFailure() { self.store.request(.dismissFailure(self.item.id)) }

    /// New Chat; then, unless it is Claude's (nothing to start, configure or remove), Start or Shut Down GPU (or what
    /// runs, greyed out), the settings, Make Mac Copy… (a GPU server's model, while This Mac's server can run), and
    /// Remove….
    func menuEntries() -> [UIElement] {
        let store = self.store
        let id = self.item.id
        var out: [UIElement] = [MenuItem("New Chat") { store.request(.newChat(id)) }]
        guard !self.item.subscription else { return out }
        out.append(MenuItem(self.item.powerTitle, disabled: !self.item.powerEnabled) { store.request(.power(id)) })
        out.append(MenuItem(self.item.settingsTitle, disabled: !self.item.idle) { store.request(.settings(id)) })
        if self.item.macCopyShown {
            out.append(MenuItem("Make Mac Copy…", disabled: !self.item.macCopyEnabled) { store.request(.macCopy(id)) })
        }
        out.append(MenuSeparator())
        out.append(MenuItem("Remove…", role: .destructive, disabled: !self.item.idle) { store.request(.remove(id)) })
        return out
    }
}

/// A Mac copy in progress: converting on the server, downloading, installing; Retry and Dismiss when it failed, × to
/// cancel it.
@Component
public final class LLMMacCopyRow: SingleChildElement {
    @Bindable let item: LLMRowItem
    let store: LanguageModelsStore

    public init(store: LanguageModelsStore, item: LLMRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(self.item.title).font(Theme.current.typography.callout).fontWeight(.medium).lineLimit(1)
                Spacer()
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(self.item.failed ? .destructive : .secondaryLabel)
                    .lineLimit(1)
                if self.item.failed {
                    Button("Retry") { self.retry() }.buttonStyle(.bordered)
                }
                if !self.item.finished {
                    Button(action: self.cancel) { Image(icon: .xmark).frame(width: 10, height: 10) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel")
                        .help("Cancel the Mac copy")
                }
            }
            if self.item.progress >= 0 {
                ProgressView(value: self.item.progress, total: 1).frame(maxWidth: .infinity)
            }
            if self.item.failed {
                Text(self.item.error).font(Theme.current.typography.footnote).foregroundColor(.destructive).lineLimit(3)
                Button("Dismiss") { self.cancel() }.buttonStyle(.borderless)
            }
        }
        .padding(8)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }

    func cancel() { self.store.request(.cancelCopy(self.item.id)) }
    func retry() { self.store.request(.retryCopy(self.item.id)) }
}
