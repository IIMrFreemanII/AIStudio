import simd

// The Swift side of the structs the shader reads. Keep the layouts identical to Shaders/Basic.metal.

/// One vertex as the shader pulls it (80 bytes): position (w = 1), normal (w = 0), uv0 in xy and uv1 in zw, tangent,
/// colour. Mirrors `Vertex` in Shaders/Basic.metal.
struct GPUVertex {
    var position: SIMD4<Float>
    var normal: SIMD4<Float>
    var uv: SIMD4<Float>
    var tangent: SIMD4<Float>
    var color: SIMD4<Float>
}

/// Per-frame data: camera matrix, eye, and one directional light. Mirrors `FrameUniforms` in Shaders/Basic.metal.
struct FrameUniforms {
    var viewProjection: simd_float4x4
    var cameraPosition: SIMD4<Float>
    /// Towards the light, normalized.
    var lightDirection: SIMD4<Float>
    /// rgb = light colour, a = ambient.
    var lightColor: SIMD4<Float>
}

/// Per-material data for the simple shading. Mirrors `MaterialUniforms` in Shaders/Basic.metal.
struct MaterialUniforms {
    var baseColorFactor: SIMD4<Float>
    /// The columns of the base colour texture's 3x3 KHR_texture_transform (xyz used, w padding).
    var uvTransform0: SIMD4<Float>
    var uvTransform1: SIMD4<Float>
    var uvTransform2: SIMD4<Float>
    var flags: UInt32
    var alphaCutoff: Float
    var pad: SIMD2<Float> = .zero

    static let hasBaseColorTexture: UInt32 = 1 << 0
    static let baseColorUsesUV1: UInt32 = 1 << 1
    static let alphaMask: UInt32 = 1 << 2
    static let alphaBlend: UInt32 = 1 << 3
    static let unlit: UInt32 = 1 << 4
}

/// Buffer, texture and sampler slots of the argument table, shared with the shader's `[[buffer(n)]]` etc.
enum ShaderSlot {
    static let vertices = 0
    static let frame = 1
    static let material = 2
    static let baseColorTexture = 0
    static let sampler = 0
}
