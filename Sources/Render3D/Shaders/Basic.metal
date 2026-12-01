#include <metal_stdlib>
using namespace metal;

// The structs below mirror GPU/ShaderTypes.swift. Keep the layouts identical.

// Positions stream: packed_float3 (12 bytes), the Swift `Float3`.

struct VertexAttributes {
    float4 tangent;
    packed_float3 normal;
    uint color;             // RGBA8 unorm, R in the low byte
    float2 uv0;
    float2 uv1;
};
static_assert(sizeof(VertexAttributes) == 48, "VertexAttributes must match Swift's 48 bytes");

struct FrameUniforms {
    float4x4 viewProjection;
    float4 cameraPosition;
    float4 lightDirection;  // towards the light, normalized
    float4 lightColor;      // rgb, a = ambient
};
static_assert(sizeof(FrameUniforms) == 112, "FrameUniforms must match Swift's 112 bytes");

struct MaterialGPU {
    float4 baseColorFactor;
    float4 uvTransform0;    // columns of the base colour texture's 3x3 transform
    float4 uvTransform1;
    float4 uvTransform2;
    texture2d<float> baseColorTexture;
    sampler baseColorSampler;
    uint flags;             // 0 hasBaseColorTexture, 1 baseColorUsesUV1, 2 alphaMask, 3 alphaBlend, 4 unlit
    float alphaCutoff;
    float2 pad;
};
static_assert(sizeof(MaterialGPU) == 96, "MaterialGPU must match Swift's 96 bytes");

struct DrawGPU {
    uint material;
    uint flags;
};
static_assert(sizeof(DrawGPU) == 8, "DrawGPU must match Swift's 8 bytes");

constant uint kHasBaseColorTexture = 1u << 0;
constant uint kBaseColorUsesUV1 = 1u << 1;
constant uint kAlphaMask = 1u << 2;
constant uint kAlphaBlend = 1u << 3;
constant uint kUnlit = 1u << 4;

struct VertexOut {
    float4 position [[position]];
    float3 normal;
    float4 uv;
    float4 color;
    uint draw [[flat]];
};

vertex VertexOut basicVertex(uint vid [[vertex_id]],
                             uint draw [[base_instance]],
                             const device packed_float3* positions [[buffer(0)]],
                             const device VertexAttributes* attributes [[buffer(1)]],
                             constant FrameUniforms& frame [[buffer(2)]]) {
    VertexAttributes a = attributes[vid];
    VertexOut out;
    out.position = frame.viewProjection * float4(float3(positions[vid]), 1.0);
    out.normal = float3(a.normal);
    out.uv = float4(a.uv0, a.uv1);
    out.color = unpack_unorm4x8_to_float(a.color);
    out.draw = draw;
    return out;
}

fragment float4 basicFragment(VertexOut in [[stage_in]],
                              bool frontFacing [[front_facing]],
                              constant FrameUniforms& frame [[buffer(2)]],
                              const device MaterialGPU* materials [[buffer(3)]],
                              const device DrawGPU* draws [[buffer(4)]]) {
    const device MaterialGPU& material = materials[draws[in.draw].material];
    float4 base = material.baseColorFactor * in.color;
    if (material.flags & kHasBaseColorTexture) {
        float2 uv = (material.flags & kBaseColorUsesUV1) ? in.uv.zw : in.uv.xy;
        float3x3 m = float3x3(material.uvTransform0.xyz, material.uvTransform1.xyz, material.uvTransform2.xyz);
        base *= material.baseColorTexture.sample(material.baseColorSampler, (m * float3(uv, 1.0)).xy);
    }
    if ((material.flags & kAlphaMask) && base.a < material.alphaCutoff) {
        discard_fragment();
    }
    float alpha = (material.flags & kAlphaBlend) ? base.a : 1.0;

    float3 rgb = base.rgb;
    if (!(material.flags & kUnlit)) {
        // Back faces of double-sided materials shade as if the normal faced the camera.
        float3 n = normalize(in.normal);
        if (!frontFacing) { n = -n; }
        float ndl = max(dot(n, normalize(frame.lightDirection.xyz)), 0.0);
        rgb *= frame.lightColor.a + ndl * frame.lightColor.rgb;
    }
    return float4(rgb * alpha, alpha);
}
