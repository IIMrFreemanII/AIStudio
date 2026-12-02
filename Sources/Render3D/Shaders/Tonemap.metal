#include <metal_stdlib>
using namespace metal;

// The tone-map pass: one full-screen triangle reads the resolved HDR image (linear, premultiplied alpha) and writes
// the final sRGB target. Debug view modes (normals and up) skip it and pass through.

// Only the leading fields are read here, but the whole struct is repeated to keep the layout one-to-one with
// Shaders/PBR.metal and GPU/ShaderTypes.swift.
struct FrameUniforms {
    float4x4 viewProjection;
    float4x4 inverseViewProjection;
    float4 cameraPosition;
    float exposure;                     // linear multiplier
    float environmentIntensity;
    float rotationCos;
    float rotationSin;
    float specularMipCount;
    uint viewMode;
    uint backgroundMode;
    float backgroundBlur;
    float4 backgroundColor;
    texturecube<float> specularCube;
    texture2d<float> brdfLUT;
    sampler environmentSampler;
    uint tonemap;                       // 0 agx, 1 aces, 2 neutral, 3 none
    uint pad;
    float4 sh[9];
    float4x4 previousViewProjection;
    float4x4 unjitteredViewProjection;
    float4 jitterAndSize;
};
static_assert(sizeof(FrameUniforms) == 512, "FrameUniforms must match Swift's 512 bytes");

constant uint kFirstDebugMode = 3;      // normals; every mode from here is shown untouched

struct TonemapOut {
    float4 position [[position]];
};

vertex TonemapOut tonemapVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    TonemapOut out;
    out.position = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);
    return out;
}

// MARK: Curves (linear sRGB in, display-referred linear sRGB out)

/// AgX (Troy Sobotka), the base look: Rec.2020 inset, log2 encoding over -12.47...4.03 EV, the sigmoid polynomial,
/// the outset, then the 2.2 power the base transform leaves for the display.
static float3 agxContrast(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return 15.5f * x4 * x2 - 40.14f * x4 * x + 31.96f * x4 - 6.868f * x2 * x + 0.4298f * x2 + 0.1191f * x - 0.00232f;
}

static float3 toneMapAgX(float3 color) {
    const float3x3 srgbToRec2020 = float3x3(float3(0.6274f, 0.0691f, 0.0164f), float3(0.3293f, 0.9195f, 0.0880f),
                                            float3(0.0433f, 0.0113f, 0.8956f));
    const float3x3 rec2020ToSrgb = float3x3(float3(1.6605f, -0.1246f, -0.0182f), float3(-0.5876f, 1.1329f, -0.1006f),
                                            float3(-0.0728f, -0.0083f, 1.1187f));
    const float3x3 inset = float3x3(float3(0.856627153315983f, 0.137318972929847f, 0.11189821299995f),
                                    float3(0.0951212405381588f, 0.761241990602591f, 0.0767994186031903f),
                                    float3(0.0482516061458583f, 0.101439036467562f, 0.811302368396859f));
    const float3x3 outset = float3x3(float3(1.1271005818144368f, -0.1413297634984383f, -0.14132976349843826f),
                                     float3(-0.11060664309660323f, 1.157823702216272f, -0.11060664309660294f),
                                     float3(-0.016493938717834573f, -0.016493938717834257f, 1.2519364065950405f));
    const float minEv = -12.47393f, maxEv = 4.026069f;
    color = inset * (srgbToRec2020 * color);
    color = log2(max(color, 1e-10f));
    color = clamp((color - minEv) / (maxEv - minEv), 0.0f, 1.0f);
    color = agxContrast(color);
    color = outset * color;
    color = pow(max(color, 0.0f), 2.2f);
    return clamp(rec2020ToSrgb * color, 0.0f, 1.0f);
}

/// ACES, Stephen Hill's fitted RRT + ODT (with the usual 1/0.6 pre-exposure).
static float3 toneMapACES(float3 color) {
    const float3 in0 = float3(0.59719f, 0.35458f, 0.04823f);
    const float3 in1 = float3(0.07600f, 0.90834f, 0.01566f);
    const float3 in2 = float3(0.02840f, 0.13383f, 0.83777f);
    const float3 out0 = float3(1.60475f, -0.53108f, -0.07367f);
    const float3 out1 = float3(-0.10208f, 1.10813f, -0.00605f);
    const float3 out2 = float3(-0.00327f, -0.07276f, 1.07602f);
    color /= 0.6f;
    color = float3(dot(in0, color), dot(in1, color), dot(in2, color));
    float3 a = color * (color + 0.0245786f) - 0.000090537f;
    float3 b = color * (0.983729f * color + 0.4329510f) + 0.238081f;
    color = a / b;
    color = float3(dot(out0, color), dot(out1, color), dot(out2, color));
    return clamp(color, 0.0f, 1.0f);
}

/// Khronos PBR Neutral.
static float3 toneMapNeutral(float3 color) {
    const float startCompression = 0.8f - 0.04f;
    const float desaturation = 0.15f;
    float x = min(color.r, min(color.g, color.b));
    float offset = x < 0.08f ? x - 6.25f * x * x : 0.04f;
    color -= offset;
    float peak = max(color.r, max(color.g, color.b));
    if (peak < startCompression) { return color; }
    const float d = 1.0f - startCompression;
    float newPeak = 1.0f - d * d / (peak + d - startCompression);
    color *= newPeak / peak;
    float g = 1.0f - 1.0f / (desaturation * (peak - newPeak) + 1.0f);
    return mix(color, float3(newPeak), g);
}

fragment float4 tonemapFragment(TonemapOut in [[stage_in]],
                                texture2d<float, access::read> hdr [[texture(0)]],
                                constant FrameUniforms& frame [[buffer(2)]]) {
    float4 c = hdr.read(uint2(in.position.xy));
    if (frame.viewMode >= kFirstDebugMode) { return c; }
    // Un-premultiply, expose, curve, premultiply again.
    float3 rgb = c.a > 0.0f ? c.rgb / c.a : float3(0.0f);
    rgb *= frame.exposure;
    if (frame.tonemap == 0u) { rgb = toneMapAgX(rgb); }
    else if (frame.tonemap == 1u) { rgb = toneMapACES(rgb); }
    else if (frame.tonemap == 2u) { rgb = toneMapNeutral(rgb); }
    rgb = clamp(rgb, 0.0f, 1.0f);
    return float4(rgb * c.a, c.a);
}
