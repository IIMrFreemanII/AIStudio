import Foundation

/// How links between sockets are drawn (View ▸ Wire Style). The workflow canvas draws and routes them with the
/// library's `NodeWireRouter`, whose styles have the same raw values.
public enum WireStyle: String, CaseIterable, Identifiable, Sendable {
    case rightAngle, curved, straight
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .rightAngle: return "Right-angle"
        case .curved: return "Curved"
        case .straight: return "Straight"
        }
    }
}
