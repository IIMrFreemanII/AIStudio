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

/// One row of the per-draw table, 8 bytes, read through `[[base_instance]]`. Mirrors `DrawGPU` in
/// Shaders/PBR.metal.
struct DrawGPU {
    var material: UInt32
    /// Reserved.
    var flags: UInt32 = 0
}

/// The 9 spherical-harmonic coefficients of FrameUniforms (float4 each).
typealias SHCoefficients = (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)

/// Per-view data (368 bytes): camera, exposure, the environment and the background. Mirrors `FrameUniforms` in
/// Shaders/PBR.metal and Shaders/Tonemap.metal. Offsets: matrices 0 and 64, camera 128, exposure / intensity /
/// rotation cos / sin 144, mip count / view mode / background mode / blur 160, background colour 176, specular
/// cube 192, BRDF LUT 200, sampler 208, tone-map curve 216, padding 220, SH from 224.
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
    var pad: UInt32 = 0
    var sh: SHCoefficients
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
    static let count = 8
    /// The tone-map pass reads the resolved HDR image from texture 0.
    static let hdrTexture = 0
}
