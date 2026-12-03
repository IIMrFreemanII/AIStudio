import Metal
import simd

// The Swift side of the structs the shaders read. Keep the layouts identical to Shaders/PBR.metal and
// Shaders/Tonemap.metal (each MSL struct has a static_assert on its size; Tests/Render3DTests/LayoutTests.swift
// checks these).

// Positions stream: `Float3` (Model3DAsset.swift), 12 bytes, `packed_float3` in MSL. Uploaded as is.

/// Per-vertex shading attributes, 48 bytes, one buffer. Mirrors `VertexAttributes` in Shaders/PBR.metal.
struct VertexAttributes {
    var tangent: SIMD4<Float>
    var normal: Float3
    /// RGBA8 unorm, R in the low byte (`unpack_unorm4x8_to_float` in MSL).
    var color: UInt32
    var uv0: SIMD2<Float>
    var uv1: SIMD2<Float>
}

/// One bindless texture input of a material, 24 bytes. Mirrors `TextureSlotGPU` in Shaders/PBR.metal.
struct TextureSlotGPU {
    var texture: MTLResourceID
    var sampler: MTLResourceID
    /// A row of the model's texture-transform table (0 = identity).
    var transform: UInt32 = 0
    /// 0 = TEXCOORD_0, 1 = TEXCOORD_1.
    var texCoord: UInt32 = 0
}

/// One row of the texture-transform table, 48 bytes: the columns of a KHR_texture_transform 3×3 (xyz used, w padding).
/// Row 0 is the identity. Mirrors `TextureTransformGPU` in Shaders/PBR.metal.
struct TextureTransformGPU: Equatable {
    var column0: SIMD4<Float>
    var column1: SIMD4<Float>
    var column2: SIMD4<Float>

    static let identity = TextureTransformGPU(column0: SIMD4(1, 0, 0, 0), column1: SIMD4(0, 1, 0, 0),
                                              column2: SIMD4(0, 0, 1, 0))

    init(column0: SIMD4<Float>, column1: SIMD4<Float>, column2: SIMD4<Float>) {
        self.column0 = column0
        self.column1 = column1
        self.column2 = column2
    }

    init(_ t: TextureTransform) {
        let c = t.matrix.columns
        self.init(column0: SIMD4(c.0, 0), column1: SIMD4(c.1, 0), column2: SIMD4(c.2, 0))
    }
}

/// The texture slots of a material, in the order of `MaterialGPU.slots` (and of the presence bits in its flags).
enum MaterialSlot {
    static let baseColor = 0, metallicRoughness = 1, normal = 2, occlusion = 3, emissive = 4
    static let clearcoat = 5, clearcoatRoughness = 6, clearcoatNormal = 7
    static let transmission = 8, thickness = 9, sheenColor = 10, sheenRoughness = 11
    static let specular = 12, specularColor = 13
    static let count = 14
    /// Slots that hold colours and are sampled as sRGB; the rest are linear data.
    static func isSRGB(_ slot: Int) -> Bool {
        slot == baseColor || slot == emissive || slot == sheenColor || slot == specularColor
    }
}

/// The 14 slots as a fixed-size tuple (contiguous, 8-byte aligned, 336 bytes).
typealias MaterialSlots = (TextureSlotGPU, TextureSlotGPU, TextureSlotGPU, TextureSlotGPU, TextureSlotGPU,
                           TextureSlotGPU, TextureSlotGPU, TextureSlotGPU, TextureSlotGPU, TextureSlotGPU,
                           TextureSlotGPU, TextureSlotGPU, TextureSlotGPU, TextureSlotGPU)

/// One row of the material table, 464 bytes: every `PBRMaterial` factor, the flags, and the 14 texture slots (each
/// with its bindless texture and sampler). Mirrors `MaterialGPU` in Shaders/PBR.metal.
///
/// Offsets: five float4 (base colour; emissive rgb + strength; attenuation colour + distance with 0 = infinite; sheen
/// colour + roughness; specular colour + factor) at 0...79, ten floats at 80...119 (metallic, roughness, normal
/// scale, occlusion strength, alpha cutoff, ior, transmission, thickness, clearcoat, clearcoat roughness), flags at
/// 120, padding at 124, slots from 128.
struct MaterialGPU {
    var baseColorFactor = SIMD4<Float>(1, 1, 1, 1)
    var emissive = SIMD4<Float>(0, 0, 0, 1)
    var attenuation = SIMD4<Float>(1, 1, 1, 0)
    var sheen = SIMD4<Float>(0, 0, 0, 0)
    var specular = SIMD4<Float>(1, 1, 1, 1)
    var metallic: Float = 1
    var roughness: Float = 1
    var normalScale: Float = 1
    var occlusionStrength: Float = 1
    var alphaCutoff: Float = 0.5
    var ior: Float = 1.5
    var transmission: Float = 0
    var thickness: Float = 0
    var clearcoat: Float = 0
    var clearcoatRoughness: Float = 0
    var flags: UInt32 = 0
    var pad: UInt32 = 0
    var slots: MaterialSlots

    /// Every slot starts as `slot` (a fallback texture).
    init(allSlots slot: TextureSlotGPU) {
        slots = (slot, slot, slot, slot, slot, slot, slot, slot, slot, slot, slot, slot, slot, slot)
    }

    mutating func setSlot(_ index: Int, _ slot: TextureSlotGPU) {
        withUnsafeMutableBytes(of: &slots) { raw in
            raw.baseAddress!.advanced(by: index * MemoryLayout<TextureSlotGPU>.stride)
                .assumingMemoryBound(to: TextureSlotGPU.self).pointee = slot
        }
    }

    func slot(_ index: Int) -> TextureSlotGPU {
        withUnsafeBytes(of: slots) { raw in
            raw.baseAddress!.advanced(by: index * MemoryLayout<TextureSlotGPU>.stride)
                .assumingMemoryBound(to: TextureSlotGPU.self).pointee
        }
    }

    // Flag bits (the shader's `kAlphaMask` ...): 0 alpha mask, 1 alpha blend, 2 unlit, 3 double sided, 4 clearcoat,
    // 5 sheen, 6 transmission, 16 + slot: the slot holds a real texture.
    static let alphaMask: UInt32 = 1 << 0
    static let alphaBlend: UInt32 = 1 << 1
    static let unlit: UInt32 = 1 << 2
    static let doubleSided: UInt32 = 1 << 3
    static let hasClearcoat: UInt32 = 1 << 4
    static let hasSheen: UInt32 = 1 << 5
    static let hasTransmission: UInt32 = 1 << 6
    static func slotPresent(_ slot: Int) -> UInt32 { 1 << UInt32(16 + slot) }
}

/// One row of the per-draw table, 8 bytes, read through `[[base_instance]]` (and, for ray-traced reflections,
/// through the hit's `geometry_id`: geometry i of the acceleration structure is draw i). Mirrors `DrawGPU` in
/// Shaders/PBR.metal.
struct DrawGPU {
    var material: UInt32
    /// The draw's first index in the index stream (a ray hit finds its triangle at `firstIndex + 3 × primitive_id`).
    var firstIndex: UInt32 = 0
    /// Bit 0 (`quadEdgesBit`): the triangles are quad pairs whose diagonal is opposite corner 1 (the wireframe skips it).
    var flags: UInt32 = 0
    var pad: UInt32 = 0

    static let quadEdgesBit: UInt32 = 1 << 0
}

/// The 9 spherical-harmonic coefficients of FrameUniforms (float4 each).
typealias SHCoefficients = (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)

/// Per-view data (512 bytes): camera, exposure, the environment and the background. Mirrors `FrameUniforms` in
/// Shaders/PBR.metal and Shaders/Tonemap.metal. Offsets: matrices 0 and 64, camera 128, exposure / intensity /
/// rotation cos / sin 144, mip count / view mode / background mode / blur 160, background colour 176, specular
/// cube 192, BRDF LUT 200, sampler 208, tone-map curve 216, sample index 220, SH from 224, previous view-projection 368, unjittered view-projection 432, jitter and size 496.
struct FrameUniforms {
    var viewProjection: simd_float4x4
    var inverseViewProjection: simd_float4x4
    var cameraPosition: SIMD4<Float>
    /// Linear multiplier (2^EV), applied by the tone-map pass.
    var exposure: Float
    var environmentIntensity: Float
    /// cos and sin of the environment's rotation about +Y.
    var rotationCos: Float
    var rotationSin: Float
    var specularMipCount: Float
    /// `RenderSettings.ViewMode.shaderIndex`.
    var viewMode: UInt32
    /// 0 environment, 1 colour, 2 transparent.
    var backgroundMode: UInt32
    var backgroundBlur: Float
    /// Linear, premultiplied.
    var backgroundColor: SIMD4<Float>
    var specularCube: MTLResourceID
    var brdfLUT: MTLResourceID
    var environmentSampler: MTLResourceID
    /// 0 agx, 1 aces, 2 neutral, 3 none (`RenderSettings.Tonemap.shaderIndex`).
    var tonemap: UInt32
    /// The ray-traced sample this frame is (0 for raster frames): seeds the random sequences.
    var sampleIndex: UInt32 = 0
    var sh: SHCoefficients
    /// The previous denoised frame's unjittered view-projection (equal to `unjitteredViewProjection` when there is none: zero motion).
    var previousViewProjection: simd_float4x4
    /// This frame's view-projection without the sub-pixel jitter (motion vectors are measured between unjittered positions).
    var unjitteredViewProjection: simd_float4x4
    /// xy: the jitter applied this frame in pixels (x right, y down: the pixel shift of the image), zw: the target width and height in pixels.
    var jitterAndSize: SIMD4<Float>
}

extension RenderSettings.ViewMode {
    /// The shader's view mode number (the order of the declaration).
    var shaderIndex: UInt32 {
        switch self {
        case .lit: 0
        case .clay: 1
        case .wireframe: 2
        case .normals: 3
        case .baseColor: 4
        case .roughness: 5
        case .metallic: 6
        case .occlusion: 7
        case .uvChecker: 8
        }
    }
}

extension RenderSettings.Tonemap {
    var shaderIndex: UInt32 {
        switch self {
        case .agx: 0
        case .aces: 1
        case .neutral: 2
        case .none: 3
        }
    }
}

/// Buffer slots of the argument table (set once per pass), shared with the shader's `[[buffer(n)]]`.
enum ShaderSlot {
    static let positions = 0
    static let attributes = 1
    static let frame = 2
    static let materials = 3
    static let draws = 4
    static let textureTransforms = 5
    /// The marker sphere's positions (`packed_float3`) and the marker instance table (`MarkerGPU`).
    static let markerMesh = 6
    static let markerInstances = 7
    /// The light-building passes' own uniforms (`PassGPU`: one row per pass).
    static let pass = 8
    /// The `LightingGPU` table of the current lights (shadow maps, contact map, ground).
    static let lighting = 9
    /// The mesh-shader path: the meshlet table (`MeshletGPU`), its vertex and packed-triangle streams, and the
    /// `MeshletRangeGPU` of the current mesh draw.
    static let meshlets = 10
    static let meshletVertices = 11
    static let meshletTriangles = 12
    static let meshletRange = 13
    /// The line overlay: the instance table (`LineGPU`) and this pass's `LineParamsGPU`.
    static let lineInstances = 14
    static let lineParams = 15
    static let count = 16
    /// The tone-map pass reads the resolved HDR image from texture 0.
    static let hdrTexture = 0
    /// The accumulation pass also reads the running average from texture 1.
    static let previousTexture = 1
}


// MARK: Lighting

/// One direct light, 32 bytes. Mirrors `LightGPU` in Shaders/PBR.metal.
struct LightGPU {
    /// xyz: unit vector toward the light; w: tan(softness) (the angular radius).
    var directionTan: SIMD4<Float>
    /// rgb: colour × intensity; w: the shadow-map layer (0, 1) or -1 for no shadow.
    var radianceLayer: SIMD4<Float>
}

typealias LightGPUs = (LightGPU, LightGPU, LightGPU, LightGPU)
typealias ShadowMatrices = (simd_float4x4, simd_float4x4)

/// The lighting table, 352 bytes (one per renderer, three slots so frames in flight never see a rewrite): up to four
/// lights, the world → shadow-clip matrices of the two shadow casters, the ground and the contact map's placement,
/// the shadow-map parameters, counts and flags, and the bindless shadow map, contact map and samplers. Mirrors
/// `LightingGPU` in Shaders/PBR.metal. Offsets: lights 0, shadow matrices 128, ground 256, contact rect 272, shadow
/// params 288, counts 304, shadow map 320, contact map 328, shadow sampler 336, linear sampler 344.
struct LightingGPU {
    var lights: LightGPUs
    /// World → shadow clip: xy in -1…1, z in 0…1 (ordinary Z: near 0, far 1).
    var shadowMatrix: ShadowMatrices
    /// x: plane height, y: fade radius, z: shadow opacity, w: contact shadow strength.
    var ground: SIMD4<Float>
    /// xy: world xz of the contact map's min corner, z: 1 / its world size, w: the height that is fully unoccluded.
    var contactRect: SIMD4<Float>
    /// x: 1 / shadow map size, y: world size of the shadow box, z: its depth range in world units, w: the world
    /// distance from clip z 0 to the model's near side (for the PCSS search).
    var shadowParams: SIMD4<Float>
    var lightCount: UInt32
    var shadowCount: UInt32
    var groundEnabled: UInt32
    /// 1 when the view mode is a lit one (lit, clay, wireframe).
    var litModes: UInt32
    var shadowMap: MTLResourceID
    var contactMap: MTLResourceID
    var shadowSampler: MTLResourceID
    var linearClampSampler: MTLResourceID
}

/// One row of the light-building passes' uniforms, 80 bytes (rows 256 bytes apart): a view-projection and four floats.
/// Mirrors `PassGPU` in Shaders/Lighting.metal.
struct PassGPU {
    var viewProjection: simd_float4x4
    var params: SIMD4<Float>
}

/// The meshlets one mesh draw covers (8 bytes). Mirrors `MeshletRange` in Shaders/PBR.metal.
struct MeshletRangeGPU {
    var first: UInt32
    var count: UInt32
}
