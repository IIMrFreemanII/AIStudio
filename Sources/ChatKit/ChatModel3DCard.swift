import MGDesign
import SwiftUI
import Viewer3D

/// A 3D model made in a chat (a version from the object tools, a GLB in a reply): its rendered picture with a "3D"
/// badge. A click opens it full-window (orbit, textured/clay/wireframe), with ← → to the other `siblings`.
struct ChatModel3DCard: View {
    @Environment(ChatsModel.self) private var model
    /// A .glb (the .usdz beside it with the same name is what's drawn) or a .usdz.
    let url: URL
    /// The viewer's name for it (nil: "3D model").
    var title: String? = nil
    var siblings: [URL]? = nil
    var siblingTitles: [String]? = nil
    var height: CGFloat = 240

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous)
        Model3DThumb(url: url)
            .frame(width: height, height: height)
            .clipShape(shape)
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    Image(systemName: "cube").font(.system(size: 10, weight: .semibold))
                    Text("3D").font(.mgFootnote)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(.black.opacity(0.55)))
                .padding(6)
            }
            .contentShape(shape)
            .onTapGesture { open() }
            .mgHelp("\(title ?? "3D model") (click to view in 3D)")
            .mgTestAnchor("model3d-card:\(url.lastPathComponent)")
    }

    func open() {
        let urls = siblings ?? [url]
        let titles = siblingTitles ?? urls.map { _ in title ?? "3D model" }
        model.chatViewer = ChatViewerItem(urls: urls, index: urls.firstIndex(of: url) ?? 0, titles: titles)
    }
}

// MARK: thumbnail

/// A thumbnail: the poster, aspect-fit; while rendering (or when there's no model file) a cube placeholder.
struct Model3DThumb: View {
    let url: URL
    @State private var poster: CGImage?

    var body: some View {
        Rectangle().fill(MG.fill)
            .overlay {
                if let poster {
                    Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit).padding(4)
                } else {
                    Image(systemName: "cube").font(.system(size: 22, weight: .light)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            .task(id: url) {
                poster = Model3DPoster.cached(url)
                if poster == nil { poster = await Model3DPoster.image(for: url) }
            }
    }
}
