import SwiftUI

/// The MetalGraphics chat inside a SwiftUI view (the 3D object's workspace): set by the app at launch.
@MainActor
package enum ChatSurfaceHosting {
    package static var make: ((ChatDocument) -> AnyView)?
}
