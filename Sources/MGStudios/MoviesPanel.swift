import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The sidebar's Movies panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.7): every saved
/// movie, newest change first, the open ones marked and the one in front selected. A click opens a movie; its menu
/// opens, closes, reveals or moves it to the Trash (after asking). The app's bridge keeps the rows.
@Component
public final class MoviesPanel: SingleChildElement {
    @Bindable let model: MoviesPanelModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore = .shared) {
        self.model = store.panel
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Movies").font(Theme.current.typography.headline)
                Spacer()
                Button(action: { self.store.request(.newMovie) }) {
                    Image(icon: .plus).foregroundColor(.secondaryLabel).frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("New Movie")
                .help("New movie (⌃⌘N)")
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.newPlaced)
                Button(action: { self.store.request(.revealFolder) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.up.forward.app")).renderingMode(.template)
                        .foregroundColor(.secondaryLabel)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Movies Folder")
                .help("Open the movies folder in Finder")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.empty {
                        Text("Make a short film from an idea: the model writes the script and shot list, then the cloud GPU renders it shot by shot. Press + to start.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        MovieRows(store: self.store, list: "movies", spacing: 0) { id in
                            MoviesPanel.row(self.store, id)
                        }
                    }
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Move “" + self.model.trashTitle + "” to the Trash?", isPresented: $model.trashShown) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { self.store.request(.confirmTrash) }
        } message: {
            Text("Its script, shots and everything generated for it go with it.")
        }
    }

    func newPlaced(_ frame: SIMD4<Float>) { self.store.place("movies-new", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("movies-new", nil) }

    static func row(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieRowItem = store.item(id) else { return EmptyElement() }
        return MovieRow(store: store, item: item)
    }
}

/// One saved movie: its film icon, its title and stage, and a dot while it is open.
@Component
public final class MovieRow: SingleChildElement {
    @Bindable let item: MovieRowItem
    let store: MoviesStore
    private var anchor = ""

    public init(store: MoviesStore, item: MovieRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(selected: self.item.active, height: 38, indent: 16, spacing: 6, action: { self.store.request(.open(self.item.id)) }) {
            Image(nsImage: MovieIcons.symbol("film")).renderingMode(.template)
                .foregroundColor(self.item.active ? .accent : .secondaryLabel)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(self.item.title).lineLimit(1)
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).lineLimit(1)
            }
            Spacer()
            if self.item.open {
                EmptyElement().frame(width: 6, height: 6).background(self.item.active ? .accent : .tertiaryLabel, in: .circle)
            }
        }
        .contextMenu(self.menuEntries)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    /// `movie-row:<title>`, as the SwiftUI panel's anchor was.
    func placed(_ frame: SIMD4<Float>) {
        let name = "movie-row:" + self.item.title
        if name != self.anchor, !self.anchor.isEmpty { self.store.place(self.anchor, nil) }
        self.anchor = name
        self.store.place(name, frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if !self.anchor.isEmpty { self.store.place(self.anchor, nil) }
        self.anchor = ""
    }

    func menuEntries() -> [UIElement] {
        let store = self.store, id = self.item.id
        var out: [UIElement] = [MenuItem("Open") { store.request(.open(id)) }]
        if self.item.open { out.append(MenuItem("Close") { store.request(.close(id)) }) }
        out.append(MenuSeparator())
        out.append(MenuItem("Reveal in Finder") { store.request(.reveal(id)) })
        out.append(MenuItem("Move to Trash…", role: .destructive) { store.request(.trash(id)) })
        return out
    }
}
