import SwiftUI

/// MetalGraphics inside a SwiftUI view: set by the app at launch.
@MainActor
package enum ChatSurfaceHosting {
    /// A 3D model in a file's preview (the coding chat's Files pane): MetalGraphics' viewer in a host of its own.
    package static var make3D: ((URL) -> AnyView)?
}
