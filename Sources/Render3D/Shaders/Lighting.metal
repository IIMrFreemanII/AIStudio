#include <metal_stdlib>
using namespace metal;

// The passes that build the studio light rig's resources (shadow maps, the contact shadow). They run when the model,
// the lights or the ground change, not per frame. The scene-side lighting (the table, PCSS lookups, the ground) is in
// PBR.metal.

/// One row of the passes' uniforms (buffer 8). Mirrors `PassGPU` in GPU/ShaderTypes.swift.
struct PassGPU {
    float4x4 viewProjection;    // 0
    float4 params;              // 64
};
static_assert(sizeof(PassGPU) == 80, "PassGPU must match Swift's 80 bytes");

// MARK: Shadow depth

/// The model's positions through a light's orthographic camera (buffer 0 positions, buffer 8 the pass row). Depth
/// only. Mask and blend materials cast solid shadows: a deliberate simplification (no per-pixel alpha in this pass).
vertex float4 shadowVertex(uint vid [[vertex_id]],
                           const device packed_float3* positions [[buffer(0)]],
                           constant PassGPU& pass [[buffer(8)]]) {
    return pass.viewProjection * float4(float3(positions[vid]), 1.0f);
}

// MARK: Contact shadow

struct ContactOut {
    float4 position [[position]];
    float height;
};

/// The model seen from below the ground looking up: depth = height above the plane, so the lowest surface wins.
vertex ContactOut contactVertex(uint vid [[vertex_id]],
                                const device packed_float3* positions [[buffer(0)]],
                                constant PassGPU& pass [[buffer(8)]]) {
    float3 p = float3(positions[vid]);
    ContactOut out;
    out.position = pass.viewProjection * float4(p, 1.0f);
    out.height = p.y - pass.params.x;
    return out;
}

fragment float contactFragment(ContactOut in [[stage_in]]) {
    return in.height;
}

// MARK: Blur

struct BlurOut {
    float4 position [[position]];
    float2 uv;
};

vertex BlurOut blurVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    BlurOut out;
    out.position = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);
    out.uv = float2(p.x, 1.0f - p.y);
    return out;
}

/// One direction of a separable Gaussian over texture 0. params.xy: one texel step, params.z: when > 0 each tap is
/// first turned from a height into occlusion (1 - smoothstep(0, z, height)), params.w: the radius in texels.
fragment float blurFragment(BlurOut in [[stage_in]],
                            texture2d<float> source [[texture(0)]],
                            constant PassGPU& pass [[buffer(8)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    const float radius = pass.params.w;
    const float sigma = max(radius * 0.5f, 0.5f);
    const float maxHeight = pass.params.z;
    float sum = 0.0f, weights = 0.0f;
    for (float i = -radius; i <= radius; i += 1.0f) {
        float v = source.sample(s, in.uv + pass.params.xy * i, level(0)).r;
        if (maxHeight > 0.0f) { v = 1.0f - smoothstep(0.0f, maxHeight, v); }
        float w = exp(-0.5f * (i * i) / (sigma * sigma));
        sum += v * w;
        weights += w;
    }
    return sum / weights;
}
