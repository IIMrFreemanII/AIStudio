import Foundation

/// How a model is drawn: plain data the viewer, the UI and the agents' tools edit, and the renderer reads
/// (`render(model, settings, camera)`). Codable so a document or a tool call can carry it.
public struct RenderSettings: Sendable, Equatable, Codable {
    public enum ViewMode: String, CaseIterable, Sendable, Codable {
        /// Full PBR with the environment.
        case lit
        /// Every surface a matte light grey, lit the same way (shape only).
        case clay
        /// Lit clay with the triangle edges drawn over it.
        case wireframe
        /// World normals as colour (n × 0.5 + 0.5).
        case normals
        /// The material's inputs on their own, unlit.
        case baseColor, roughness, metallic, occlusion
        /// A checker in UV space (UV seams and stretching).
        case uvChecker
    }

    public enum Tonemap: String, CaseIterable, Sendable, Codable {
        case agx, aces, neutral, none
    }

    public enum Background: Sendable, Equatable, Codable {
        /// The environment itself; `blur` 0 is sharp, 1 the blurriest prefiltered level.
        case environment(blur: Float)
        /// A flat colour, linear RGBA.
        case color(SIMD4<Float>)
        /// Nothing: alpha 0 (for compositing, thumbnails and the app's own backdrop).
        case transparent
    }

    public var viewMode: ViewMode = .lit
    public var environment: BundledEnvironment = .studio
    /// Radians around +Y.
    public var environmentRotation: Float = 0
    /// Multiplies the environment's light.
    public var environmentIntensity: Float = 1
    public var background: Background = .environment(blur: 0.6)
    /// Exposure in stops (EV), applied before tone mapping.
    public var exposure: Float = 0
    public var tonemap: Tonemap = .agx

    public init() {}
}

/// The HDR environments bundled with the app (Poly Haven, CC0), 2K equirectangular Radiance files in
/// `Sources/Render3D/Environments/`.
public enum BundledEnvironment: String, CaseIterable, Sendable, Codable {
    case studio, outdoor, warehouse, sunset

    public var title: String {
        switch self {
        case .studio: "Studio"
        case .outdoor: "Outdoor"
        case .warehouse: "Warehouse"
        case .sunset: "Sunset"
        }
    }

    /// The file's name in the bundle's `Environments` folder.
    public var fileName: String {
        switch self {
        case .studio: "studio_small_09_2k.hdr"
        case .outdoor: "kloofendal_48d_partly_cloudy_puresky_2k.hdr"
        case .warehouse: "empty_warehouse_01_2k.hdr"
        case .sunset: "venice_sunset_2k.hdr"
        }
    }

    public var url: URL? {
        Bundle.module.url(forResource: fileName, withExtension: nil, subdirectory: "Environments")
    }
}
