import SwiftUI

/// The MetalGraphics chat inside a SwiftUI view (the 3D object's workspace): set by the app at launch.
@MainActor
package enum ChatSurfaceHosting {
    package static var make: ((ChatDocument) -> AnyView)?
    /// A 3D model in a file's preview (the coding chat's Files pane): MetalGraphics' viewer in a host of its own.
    package static var make3D: ((URL) -> AnyView)?
}
