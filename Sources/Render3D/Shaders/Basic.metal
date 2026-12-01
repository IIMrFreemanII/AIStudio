#include <metal_stdlib>
using namespace metal;

// The structs below mirror GPU/ShaderTypes.swift. Keep the layouts identical.

struct Vertex {
    float4 position;   // w = 1
    float4 normal;     // w = 0
    float4 uv;         // xy = uv0, zw = uv1
    float4 tangent;
    float4 color;
};

struct FrameUniforms {
    float4x4 viewProjection;
    float4 cameraPosition;
    float4 lightDirection;  // towards the light, normalized
    float4 lightColor;      // rgb, a = ambient
};

struct MaterialUniforms {
    float4 baseColorFactor;
    float4 uvTransform0;    // columns of the base colour texture's 3x3 transform
    float4 uvTransform1;
    float4 uvTransform2;
    uint flags;             // 0 hasBaseColorTexture, 1 baseColorUsesUV1, 2 alphaMask, 3 alphaBlend, 4 unlit
    float alphaCutoff;
    float2 pad;
};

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
};

vertex VertexOut basicVertex(uint vid [[vertex_id]],
                             device const Vertex* vertices [[buffer(0)]],
                             constant FrameUniforms& frame [[buffer(1)]]) {
    Vertex v = vertices[vid];
    VertexOut out;
    out.position = frame.viewProjection * v.position;
    out.normal = v.normal.xyz;
    out.uv = v.uv;
    out.color = v.color;
    return out;
}

fragment float4 basicFragment(VertexOut in [[stage_in]],
                              bool frontFacing [[front_facing]],
                              constant FrameUniforms& frame [[buffer(1)]],
                              constant MaterialUniforms& material [[buffer(2)]],
                              texture2d<float> baseColorTexture [[texture(0)]],
                              sampler baseColorSampler [[sampler(0)]]) {
    float4 base = material.baseColorFactor * in.color;
    if (material.flags & kHasBaseColorTexture) {
        float2 uv = (material.flags & kBaseColorUsesUV1) ? in.uv.zw : in.uv.xy;
        float3x3 m = float3x3(material.uvTransform0.xyz, material.uvTransform1.xyz, material.uvTransform2.xyz);
        base *= baseColorTexture.sample(baseColorSampler, (m * float3(uv, 1.0)).xy);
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
