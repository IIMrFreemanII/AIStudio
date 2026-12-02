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

    /// Direct lights on top of the environment (`.none` = environment only). `customLights`, when set, replaces the
    /// preset's lights (for agent tools).
    public var lightRig: LightRig = .none
    public var customLights: [Light3D]?
    /// A shadow catcher under the model (off by default).
    public var ground = Ground()

    /// Ray-traced extras (off by default): soft shadows, ambient occlusion and reflections, refined over many
    /// samples. The live view traces denoised frames while things move (or rasterizes, `whileMoving` off) and
    /// accumulates samples once they're still; offscreen renders take `samples` samples per image.
    public var rayTracing = RayTracing()

    /// Bloom, depth of field and vignette on the HDR image before the tone curve (all off by default).
    public var post = PostEffects()

    /// Draw the opaque geometry with mesh shaders that skip clusters of triangles (meshlets) outside the view or
    /// facing away; off draws every triangle through the vertex pipeline (same image).
    public var meshletCulling = true

    /// The lights actually drawn: `customLights`, else the rig's preset (at most `Light3D.maxCount`, first ones win).
    public var lights: [Light3D] { Array((customLights ?? lightRig.lights).prefix(Light3D.maxCount)) }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case viewMode, environment, environmentRotation, environmentIntensity, background, exposure, tonemap,
             lightRig, customLights, ground, rayTracing, post, meshletCulling
    }

    /// Missing keys keep their defaults, so settings saved or sent before a field existed still decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RenderSettings()
        viewMode = try c.decodeIfPresent(ViewMode.self, forKey: .viewMode) ?? d.viewMode
        environment = try c.decodeIfPresent(BundledEnvironment.self, forKey: .environment) ?? d.environment
        environmentRotation = try c.decodeIfPresent(Float.self, forKey: .environmentRotation) ?? d.environmentRotation
        environmentIntensity = try c.decodeIfPresent(Float.self, forKey: .environmentIntensity)
            ?? d.environmentIntensity
        background = try c.decodeIfPresent(Background.self, forKey: .background) ?? d.background
        exposure = try c.decodeIfPresent(Float.self, forKey: .exposure) ?? d.exposure
        tonemap = try c.decodeIfPresent(Tonemap.self, forKey: .tonemap) ?? d.tonemap
        lightRig = try c.decodeIfPresent(LightRig.self, forKey: .lightRig) ?? d.lightRig
        customLights = try c.decodeIfPresent([Light3D].self, forKey: .customLights)
        ground = try c.decodeIfPresent(Ground.self, forKey: .ground) ?? d.ground
        rayTracing = try c.decodeIfPresent(RayTracing.self, forKey: .rayTracing) ?? d.rayTracing
        post = try c.decodeIfPresent(PostEffects.self, forKey: .post) ?? d.post
        meshletCulling = try c.decodeIfPresent(Bool.self, forKey: .meshletCulling) ?? d.meshletCulling
    }
}

/// Lens and camera effects on the HDR image, applied in this order before exposure and the tone curve: depth of
/// field, bloom, vignette. They apply to the lit, clay and wireframe view modes (debug views stay untouched), in the
/// live view and in offscreen renders (EXR stills included).
public struct PostEffects: Sendable, Equatable, Codable {
    public var depthOfField = DepthOfField()
    public var bloom = Bloom()
    public var vignette = Vignette()

    public var anyEnabled: Bool { depthOfField.enabled || bloom.enabled || vignette.enabled }

    public init(depthOfField: DepthOfField = DepthOfField(), bloom: Bloom = Bloom(), vignette: Vignette = Vignette()) {
        self.depthOfField = depthOfField
        self.bloom = bloom
        self.vignette = vignette
    }

    /// A lens blur by distance: sharp within `focusRange` of `focusDistance`, blurrier in front of and behind that.
    /// The blur radius in pixels is `aperture × maxBlur × image height × max(|distance − focus| − focusRange × focus,
    /// 0) / distance` (capped at `maxBlur × height`), so it depends only on distance ratios, not on the model's size:
    /// anything at infinity blurs by `aperture × maxBlur`. The default range keeps a framed model sharp (it spans
    /// about ±32 % of the camera distance) and blurs what lies beyond it; 0 is a plain thin lens.
    public struct DepthOfField: Sendable, Equatable, Codable {
        public var enabled = false
        /// The sharp distance from the camera in world units; nil focuses on the orbit target (the model's centre
        /// when framed).
        public var focusDistance: Float?
        /// Blur strength, 0…1.
        public var aperture: Float = 0.5
        /// The largest blur radius as a share of the image height (0.02 = 20 px on a 1000 px image).
        public var maxBlur: Float = 0.02
        /// The share of `focusDistance` in front of and behind it that stays sharp.
        public var focusRange: Float = 0.35

        public init(enabled: Bool = false, focusDistance: Float? = nil, aperture: Float = 0.5, maxBlur: Float = 0.02,
                    focusRange: Float = 0.35) {
            self.enabled = enabled
            self.focusDistance = focusDistance
            self.aperture = aperture
            self.maxBlur = maxBlur
            self.focusRange = focusRange
        }

        private enum CodingKeys: String, CodingKey { case enabled, focusDistance, aperture, maxBlur, focusRange }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = DepthOfField()
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
            focusDistance = try c.decodeIfPresent(Float.self, forKey: .focusDistance)
            aperture = try c.decodeIfPresent(Float.self, forKey: .aperture) ?? d.aperture
            maxBlur = try c.decodeIfPresent(Float.self, forKey: .maxBlur) ?? d.maxBlur
            focusRange = try c.decodeIfPresent(Float.self, forKey: .focusRange) ?? d.focusRange
        }
    }

    /// A soft glow around bright parts: the image blurred over a chain of half sizes, added back on top.
    public struct Bloom: Sendable, Equatable, Codable {
        public var enabled = false
        /// How much of the blurred light is added, 0…1 (0.05 is a soft glow on highlights).
        public var intensity: Float = 0.05
        /// Spread of the glow: 1 is the default, 0.5 tighter, 2 wider.
        public var radius: Float = 1

        public init(enabled: Bool = false, intensity: Float = 0.05, radius: Float = 1) {
            self.enabled = enabled
            self.intensity = intensity
            self.radius = radius
        }

        private enum CodingKeys: String, CodingKey { case enabled, intensity, radius }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Bloom()
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
            intensity = try c.decodeIfPresent(Float.self, forKey: .intensity) ?? d.intensity
            radius = try c.decodeIfPresent(Float.self, forKey: .radius) ?? d.radius
        }
    }

    /// Darker corners, like a lens's light falloff.
    public struct Vignette: Sendable, Equatable, Codable {
        public var enabled = false
        /// How dark the corners get, 0…1.
        public var intensity: Float = 0.35
        /// How far in the falloff reaches, 0…1 (larger is softer and wider).
        public var smoothness: Float = 0.5

        public init(enabled: Bool = false, intensity: Float = 0.35, smoothness: Float = 0.5) {
            self.enabled = enabled
            self.intensity = intensity
            self.smoothness = smoothness
        }

        private enum CodingKeys: String, CodingKey { case enabled, intensity, smoothness }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Vignette()
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
            intensity = try c.decodeIfPresent(Float.self, forKey: .intensity) ?? d.intensity
            smoothness = try c.decodeIfPresent(Float.self, forKey: .smoothness) ?? d.smoothness
        }
    }
}

/// A directional light, fixed in world space (it doesn't follow the camera), so its shadows are built once per
/// model and rig, not per frame.
public struct Light3D: Sendable, Equatable, Codable {
    public static let maxCount = 4
    /// At most this many lights cast shadows (a 2D-array shadow map layer each); later casters don't.
    public static let maxShadowCasters = 2

    /// Where the light comes from: radians right of the front (+Z, the default camera side), and radians up.
    public var azimuth: Float
    public var elevation: Float
    /// Linear RGB.
    public var color: SIMD3<Float>
    /// 1 lights a white matte surface facing it to 1.0, like a uniform environment of 1.
    public var intensity: Float
    /// The light's angular radius in radians: 0 is hard, larger gives softer shadows and highlights.
    public var softness: Float
    public var castsShadow: Bool

    public init(azimuth: Float, elevation: Float, color: SIMD3<Float> = SIMD3(1, 1, 1), intensity: Float,
                softness: Float = 0.05, castsShadow: Bool = false) {
        self.azimuth = azimuth
        self.elevation = elevation
        self.color = color
        self.intensity = intensity
        self.softness = softness
        self.castsShadow = castsShadow
    }

    /// Unit vector from the model toward the light (glTF space: +Y up, +Z front).
    public var direction: SIMD3<Float> {
        SIMD3(cos(elevation) * sin(azimuth), sin(elevation), cos(elevation) * cos(azimuth))
    }
}

/// Light presets. Starting values, tuned by eye on Hunyuan3D results.
public enum LightRig: String, CaseIterable, Sendable, Codable {
    case none, studio, soft, dramatic

    public var title: String {
        switch self {
        case .none: "Environment only"
        case .studio: "Studio"
        case .soft: "Soft"
        case .dramatic: "Dramatic"
        }
    }

    private static func deg(_ d: Float) -> Float { d * .pi / 180 }

    public var lights: [Light3D] {
        switch self {
        case .none:
            return []
        case .studio:
            // Three-point: a warm key front-left and high (shadows), a cool fill right, a rim from behind.
            return [Light3D(azimuth: Self.deg(-40), elevation: Self.deg(50), color: SIMD3(1, 0.96, 0.9), intensity: 2.2,
                            softness: Self.deg(4), castsShadow: true),
                    Light3D(azimuth: Self.deg(70), elevation: Self.deg(20), color: SIMD3(0.9, 0.95, 1), intensity: 0.6),
                    Light3D(azimuth: Self.deg(160), elevation: Self.deg(35), intensity: 1.4, softness: Self.deg(2))]
        case .soft:
            // One big soft key from above-front, nearly shadowless.
            return [Light3D(azimuth: Self.deg(-20), elevation: Self.deg(65), intensity: 1.5, softness: Self.deg(14),
                            castsShadow: true)]
        case .dramatic:
            // A hard low side key and a strong rim.
            return [Light3D(azimuth: Self.deg(-80), elevation: Self.deg(25), color: SIMD3(1, 0.92, 0.82), intensity: 3.0,
                            softness: Self.deg(1.5), castsShadow: true),
                    Light3D(azimuth: Self.deg(150), elevation: Self.deg(30), color: SIMD3(0.85, 0.9, 1), intensity: 2.0,
                            softness: Self.deg(1.5))]
        }
    }
}

/// A shadow catcher: an invisible plane at the bottom of the model's bounds that only darkens what's behind it
/// (the background, or nothing in a transparent image) with the lights' shadows and a soft contact shadow.
public struct Ground: Sendable, Equatable, Codable {
    public var enabled = false
    /// How dark the shadow-casting lights' shadows get (0…1).
    public var shadowOpacity: Float = 0.75
    /// How dark the soft contact shadow right under the model gets (0…1); it stands in for the environment's
    /// occlusion.
    public var contactShadow: Float = 0.6

    public init(enabled: Bool = false, shadowOpacity: Float = 0.75, contactShadow: Float = 0.6) {
        self.enabled = enabled
        self.shadowOpacity = shadowOpacity
        self.contactShadow = contactShadow
    }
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

/// Ray-traced shadows, ambient occlusion and reflections against the model's acceleration structure (plus the ground
/// plane analytically). Each sample traces one ray of each enabled kind per pixel with a new random sequence and a
/// sub-pixel jitter; the samples are averaged.
public struct RayTracing: Sendable, Equatable, Codable {
    public var enabled = false
    /// Replace the shadow maps (and the ground's contact map) with traced shadow rays toward each light's disc.
    public var shadows = true
    /// Occlude the environment light with short hemisphere rays (`aoRadius` × the bounds radius).
    public var ambientOcclusion = true
    /// Trace a GGX-sampled reflection ray on glossy surfaces (roughness below `reflectionMaxRoughness`) instead of
    /// looking the reflection up in the environment only.
    public var reflections = true
    public var aoRadius: Float = 0.3
    public var reflectionMaxRoughness: Float = 0.6
    /// Samples to accumulate: the live view stops rendering once it has them; offscreen renders take this many.
    public var samples = 64
    /// The live view while the camera moves: one traced sample per frame at 1/`movingScale` of the size per side,
    /// denoised and upscaled by MetalFX (on GPUs that support it). Off: raster frames while moving.
    public var whileMoving = true
    /// How much smaller (per side) the moving frames are traced than shown, clamped to what MetalFX supports (1–3).
    public var movingScale: Float = 2
    /// MetalFX frame interpolation of the denoised moving frames: every other display refresh shows an in-between
    /// frame made from the last two traced ones, so tracing gets two refreshes per frame.
    public var frameInterpolation: FrameInterpolation = .auto

    /// When the live view interpolates its denoised moving frames.
    public enum FrameInterpolation: String, Sendable, Equatable, Codable, CaseIterable {
        /// Never: every refresh shows a traced frame.
        case off
        /// When the traced frames take longer than a display refresh (measured with GPU timestamps).
        case auto
        /// Always while denoising (tests, and slow GPUs).
        case always
    }

    public init(enabled: Bool = false, shadows: Bool = true, ambientOcclusion: Bool = true, reflections: Bool = true,
                aoRadius: Float = 0.3, reflectionMaxRoughness: Float = 0.6, samples: Int = 64,
                whileMoving: Bool = true, movingScale: Float = 2, frameInterpolation: FrameInterpolation = .auto) {
        self.enabled = enabled
        self.shadows = shadows
        self.ambientOcclusion = ambientOcclusion
        self.reflections = reflections
        self.aoRadius = aoRadius
        self.reflectionMaxRoughness = reflectionMaxRoughness
        self.samples = samples
        self.whileMoving = whileMoving
        self.movingScale = movingScale
        self.frameInterpolation = frameInterpolation
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, shadows, ambientOcclusion, reflections, aoRadius, reflectionMaxRoughness, samples, whileMoving,
             movingScale, frameInterpolation
    }

    /// Missing keys keep their defaults, so settings saved before a field existed still decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RayTracing()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        shadows = try c.decodeIfPresent(Bool.self, forKey: .shadows) ?? d.shadows
        ambientOcclusion = try c.decodeIfPresent(Bool.self, forKey: .ambientOcclusion) ?? d.ambientOcclusion
        reflections = try c.decodeIfPresent(Bool.self, forKey: .reflections) ?? d.reflections
        aoRadius = try c.decodeIfPresent(Float.self, forKey: .aoRadius) ?? d.aoRadius
        reflectionMaxRoughness = try c.decodeIfPresent(Float.self, forKey: .reflectionMaxRoughness)
            ?? d.reflectionMaxRoughness
        samples = try c.decodeIfPresent(Int.self, forKey: .samples) ?? d.samples
        whileMoving = try c.decodeIfPresent(Bool.self, forKey: .whileMoving) ?? d.whileMoving
        movingScale = try c.decodeIfPresent(Float.self, forKey: .movingScale) ?? d.movingScale
        frameInterpolation = try c.decodeIfPresent(FrameInterpolation.self, forKey: .frameInterpolation)
            ?? d.frameInterpolation
    }
}
