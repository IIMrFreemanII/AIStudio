import Metal
import simd

// The Swift side of the structs the shader reads. Keep the layouts identical to Shaders/Basic.metal (each MSL struct
// has a static_assert on its size; Tests/Render3DTests/LayoutTests.swift checks these).

// Positions stream: `Float3` (Model3DAsset.swift), 12 bytes, `packed_float3` in MSL. Uploaded as is.

/// Per-vertex shading attributes, 48 bytes, one buffer. Mirrors `VertexAttributes` in Shaders/Basic.metal.
struct VertexAttributes {
    var tangent: SIMD4<Float>
    var normal: Float3
    /// RGBA8 unorm, R in the low byte (`unpack_unorm4x8_to_float` in MSL).
    var color: UInt32
    var uv0: SIMD2<Float>
    var uv1: SIMD2<Float>
}

/// Per-view data: camera matrix, eye, and one directional light (112 bytes). Mirrors `FrameUniforms` in
/// Shaders/Basic.metal.
struct FrameUniforms {
    var viewProjection: simd_float4x4
    var cameraPosition: SIMD4<Float>
    /// Towards the light, normalized.
    var lightDirection: SIMD4<Float>
    /// rgb = light colour, a = ambient.
    var lightColor: SIMD4<Float>
}

/// One row of the material table, 96 bytes, with the bindless texture and sampler handles inside. Mirrors
/// `MaterialGPU` in Shaders/Basic.metal.
struct MaterialGPU {
    var baseColorFactor: SIMD4<Float>
    /// The columns of the base colour texture's 3x3 KHR_texture_transform (xyz used, w padding).
    var uvTransform0: SIMD4<Float>
    var uvTransform1: SIMD4<Float>
    var uvTransform2: SIMD4<Float>
    var baseColorTexture: MTLResourceID
    var baseColorSampler: MTLResourceID
    var flags: UInt32
    var alphaCutoff: Float
    var pad: SIMD2<Float> = .zero

    static let hasBaseColorTexture: UInt32 = 1 << 0
    static let baseColorUsesUV1: UInt32 = 1 << 1
    static let alphaMask: UInt32 = 1 << 2
    static let alphaBlend: UInt32 = 1 << 3
    static let unlit: UInt32 = 1 << 4
}

/// One row of the per-draw table, 8 bytes, read through `[[base_instance]]`. Mirrors `DrawGPU` in
/// Shaders/Basic.metal.
struct DrawGPU {
    var material: UInt32
    /// Reserved.
    var flags: UInt32 = 0
}

/// Buffer slots of the argument table (set once per pass), shared with the shader's `[[buffer(n)]]`.
enum ShaderSlot {
    static let positions = 0
    static let attributes = 1
    static let frame = 2
    static let materials = 3
    static let draws = 4
    static let count = 5
}
