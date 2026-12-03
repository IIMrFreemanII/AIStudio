#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace metal::raytracing;

// Image-based PBR: glTF metallic-roughness plus clearcoat, sheen, transmission/volume, specular/ior, emissive
// strength and unlit, lit by the environment only (prefiltered specular cube, SH9 irradiance, split-sum LUT). The
// scene pass writes linear HDR radiance (premultiplied, before exposure); Tonemap.metal turns it into the final image.
//
// The structs below mirror GPU/ShaderTypes.swift. Keep the layouts identical.

struct VertexAttributes {
    float4 tangent;
    packed_float3 normal;
    uint color;             // RGBA8 unorm, R in the low byte
    float2 uv0;
    float2 uv1;
};
static_assert(sizeof(VertexAttributes) == 48, "VertexAttributes must match Swift's 48 bytes");

struct TextureSlotGPU {
    texture2d<float> tex;
    sampler smp;
    uint transform;         // row of the texture-transform table, 0 = identity
    uint texCoord;          // 0 or 1
};
static_assert(sizeof(TextureSlotGPU) == 24, "TextureSlotGPU must match Swift's 24 bytes");

struct TextureTransformGPU {
    float4 c0;              // the columns of the 3x3 (xyz used)
    float4 c1;
    float4 c2;
};
static_assert(sizeof(TextureTransformGPU) == 48, "TextureTransformGPU must match Swift's 48 bytes");

struct MaterialGPU {
    float4 baseColorFactor;     // 0
    float4 emissive;            // 16: rgb, w = strength
    float4 attenuation;         // 32: rgb colour, w = distance (0 = infinite)
    float4 sheen;               // 48: rgb colour, w = roughness
    float4 specular;            // 64: rgb colour, w = factor
    float metallic;             // 80
    float roughness;
    float normalScale;
    float occlusionStrength;
    float alphaCutoff;          // 96
    float ior;
    float transmission;
    float thickness;
    float clearcoat;            // 112
    float clearcoatRoughness;
    uint flags;                 // 120
    uint pad;
    TextureSlotGPU slots[14];   // 128
};
static_assert(sizeof(MaterialGPU) == 464, "MaterialGPU must match Swift's 464 bytes");
static_assert(__builtin_offsetof(MaterialGPU, flags) == 120, "MaterialGPU.flags offset");
static_assert(__builtin_offsetof(MaterialGPU, slots) == 128, "MaterialGPU.slots offset");

struct FrameUniforms {
    float4x4 viewProjection;            // 0
    float4x4 inverseViewProjection;     // 64
    float4 cameraPosition;              // 128
    float exposure;                     // 144: linear multiplier
    float environmentIntensity;
    float rotationCos;
    float rotationSin;
    float specularMipCount;             // 160
    uint viewMode;
    uint backgroundMode;                // 0 environment, 1 colour, 2 transparent
    float backgroundBlur;
    float4 backgroundColor;             // 176: linear, premultiplied
    texturecube<float> specularCube;    // 192
    texture2d<float> brdfLUT;           // 200
    sampler environmentSampler;         // 208
    uint tonemap;                       // 216
    uint sampleIndex;                   // 220: the ray-traced sample this frame is (0 for raster frames)
    float4 sh[9];                       // 224
    float4x4 previousViewProjection;    // 368: the previous denoised frame's unjittered view-projection
    float4x4 unjitteredViewProjection;  // 432: this frame's view-projection without the sub-pixel jitter
    float4 jitterAndSize;               // 496: xy the applied jitter in pixels (y down), zw the target size in pixels
};
static_assert(sizeof(FrameUniforms) == 512, "FrameUniforms must match Swift's 512 bytes");
static_assert(__builtin_offsetof(FrameUniforms, previousViewProjection) == 368, "FrameUniforms.previousViewProjection offset");
static_assert(__builtin_offsetof(FrameUniforms, unjitteredViewProjection) == 432, "FrameUniforms.unjitteredViewProjection offset");
static_assert(__builtin_offsetof(FrameUniforms, jitterAndSize) == 496, "FrameUniforms.jitterAndSize offset");
static_assert(__builtin_offsetof(FrameUniforms, specularCube) == 192, "FrameUniforms.specularCube offset");
static_assert(__builtin_offsetof(FrameUniforms, sh) == 224, "FrameUniforms.sh offset");

struct DrawGPU {
    uint material;
    uint firstIndex;        // the draw's first index in the index stream
    uint flags;             // bit 0: quad pairs, the diagonal opposite corner 1 (hidden in the wireframe)
    uint pad;
};
static_assert(sizeof(DrawGPU) == 16, "DrawGPU must match Swift's 16 bytes");
constant uint kDrawQuadEdges = 1u;

/// One marker (a pin) of the instance table: the centre already lifted off the surface, the radius, linear colour.
struct MarkerGPU {
    packed_float3 center;   // 0
    float radius;           // 12
    float4 color;           // 16
};
static_assert(sizeof(MarkerGPU) == 32, "MarkerGPU must match Swift's 32 bytes");
static_assert(__builtin_offsetof(MarkerGPU, color) == 16, "MarkerGPU.color offset");

/// One line segment of the line overlay's instance table (buffer 6). Mirrors `LineGPU` in GPU/Lines.swift.
struct LineGPU {
    packed_float3 a;        // 0
    packed_float3 b;        // 12
    uint color;             // 24: RGBA8, r in the low byte, linear
    float pad;              // 28
};
static_assert(sizeof(LineGPU) == 32, "LineGPU must match Swift's 32 bytes");
static_assert(__builtin_offsetof(LineGPU, b) == 12, "LineGPU.b offset");
static_assert(__builtin_offsetof(LineGPU, color) == 24, "LineGPU.color offset");

/// What the line overlay needs per pass (buffer 7). Mirrors `LineParamsGPU` in GPU/Lines.swift.
struct LineParamsGPU {
    float2 viewport;        // 0: the target size in pixels
    float width;            // 8: the line width in pixels
    float pad;              // 12
};
static_assert(sizeof(LineParamsGPU) == 16, "LineParamsGPU must match Swift's 16 bytes");

/// One direct light. Mirrors `LightGPU` in GPU/ShaderTypes.swift.
struct LightGPU {
    float4 directionTan;    // xyz: unit vector toward the light, w: tan(softness)
    float4 radianceLayer;   // rgb: colour * intensity, w: shadow layer (0, 1) or -1
};
static_assert(sizeof(LightGPU) == 32, "LightGPU must match Swift's 32 bytes");

/// The lighting table (buffer 9). Mirrors `LightingGPU` in GPU/ShaderTypes.swift.
struct LightingGPU {
    LightGPU lights[4];                 // 0
    float4x4 shadowMatrix[2];           // 128: world -> shadow clip (xy -1...1, z 0...1)
    float4 ground;                      // 256: x plane height, y fade radius, z shadow opacity, w contact shadow
    float4 contactRect;                 // 272: xy world xz of the map's min corner, z 1 / world size, w max height
    float4 shadowParams;                // 288: x 1 / map size, y box world size, z depth range, w near offset
    uint lightCount;                    // 304
    uint shadowCount;
    uint groundEnabled;
    uint litModes;
    depth2d_array<float> shadowMap;     // 320
    texture2d<float> contactMap;        // 328
    sampler shadowSampler;              // 336: compare (less or equal), border = depth 1
    sampler linearClampSampler;         // 344
};
static_assert(sizeof(LightingGPU) == 352, "LightingGPU must match Swift's 352 bytes");
static_assert(__builtin_offsetof(LightingGPU, shadowMatrix) == 128, "LightingGPU.shadowMatrix offset");
static_assert(__builtin_offsetof(LightingGPU, ground) == 256, "LightingGPU.ground offset");
static_assert(__builtin_offsetof(LightingGPU, lightCount) == 304, "LightingGPU.lightCount offset");
static_assert(__builtin_offsetof(LightingGPU, shadowMap) == 320, "LightingGPU.shadowMap offset");

/// The ray-tracing row that follows the lighting table in its slot (offset 352). Mirrors `RayTracingGPU` in
/// GPU/RayTracing.swift. All flags are 0 for raster frames.
struct RayTracingGPU {
    primitive_acceleration_structure accel;     // 0
    const device uint* indices;                 // 8: the index stream
    uint flags;                                 // 16: bit 0 shadows, 1 ambient occlusion, 2 reflections
    float aoDistance;                           // 20
    float reflectionMaxRoughness;               // 24
    float rayEpsilon;                           // 28
    float contactDistance;                      // 32
    uint pad0;
    uint pad1;
    uint pad2;
};
static_assert(sizeof(RayTracingGPU) == 48, "RayTracingGPU must match Swift's 48 bytes");
static_assert(__builtin_offsetof(RayTracingGPU, flags) == 16, "RayTracingGPU.flags offset");
static_assert(__builtin_offsetof(RayTracingGPU, contactDistance) == 32, "RayTracingGPU.contactDistance offset");

/// Buffer 9: the lighting table and, right after it, the ray-tracing row.
struct LightingBlock {
    LightingGPU lighting;
    RayTracingGPU rt;
};
static_assert(__builtin_offsetof(LightingBlock, rt) == 352, "LightingBlock.rt offset");

// Function constant 0: the ray-tracing variant of the PBR and ground fragments (undefined = the raster one, with no
// ray-tracing code in it).
constant bool kRayTracing [[function_constant(0)]];
constant bool rtOn = is_function_constant_defined(kRayTracing) ? kRayTracing : false;

// Function constant 1: the scene fragments also write the G-buffer (diffuse and specular albedo, normal, roughness,
// motion) of a denoised ray-traced frame into colour attachments 1-5.
constant bool kGBuffer [[function_constant(1)]];
constant bool gbufOn = is_function_constant_defined(kGBuffer) ? kGBuffer : false;

/// The scene pass's fragment output. Attachment 0 is the HDR colour; the rest exist only in G-buffer pipelines.
struct SceneOut {
    float4 color [[color(0)]];
    float4 diffuseAlbedo [[color(1), function_constant(kGBuffer)]];     // rgba8Unorm
    float4 specularAlbedo [[color(2), function_constant(kGBuffer)]];    // rgba8Unorm
    float4 normal [[color(3), function_constant(kGBuffer)]];            // rgba16Float: world unit normal, w 0
    float roughness [[color(4), function_constant(kGBuffer)]];          // r16Float, perceptual
    float2 motion [[color(5), function_constant(kGBuffer)]];            // rg16Float, pixels
    float hitDistance [[color(6), function_constant(kGBuffer)]];        // r16Float: the reflection ray's hit distance
};

/// What a scene fragment knows for the G-buffer.
struct SurfaceData {
    float3 diffuse = float3(0.0f);
    float3 specular = float3(0.0f);
    float3 normal = float3(0.0f);
    float roughness = 1.0f;
    float2 motion = float2(0.0f);
    /// World distance to what the traced reflection ray hit (`kMissDistance` for the environment, 0 untraced).
    float hitDistance = 0.0f;
};

/// The hit distance written for a reflection ray that sees the environment (far, within half-float range).
constant float kMissDistance = 60000.0f;

/// Pixel position of a clip-space point (x right, y down).
static float2 clipToPixel(float4 c, float2 size) {
    float2 ndc = c.xy / c.w;
    return float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f) * size;
}

/// Where the point (w = 1) or direction (w = 0) `p` was in the previous frame, relative to now, in pixels (y down).
static float2 motionPixels(constant FrameUniforms& f, float4 p) {
    float2 size = f.jitterAndSize.zw;
    return clipToPixel(f.previousViewProjection * p, size) - clipToPixel(f.unjitteredViewProjection * p, size);
}

static SceneOut sceneOut(float4 color, SurfaceData s) {
    SceneOut out;
    out.color = color;
    if (gbufOn) {
        out.diffuseAlbedo = float4(saturate(s.diffuse), 1.0f);
        out.specularAlbedo = float4(saturate(s.specular), 1.0f);
        out.normal = float4(s.normal, 0.0f);
        out.roughness = s.roughness;
        out.motion = s.motion;
        out.hitDistance = s.hitDistance;
    }
    return out;
}
constant uint kRTShadows = 1u << 0, kRTAmbientOcclusion = 1u << 1, kRTReflections = 1u << 2;

// Material flag bits.
constant uint kAlphaMask = 1u << 0;
constant uint kAlphaBlend = 1u << 1;
constant uint kUnlit = 1u << 2;
constant uint kHasClearcoat = 1u << 4;
constant uint kHasSheen = 1u << 5;
constant uint kHasTransmission = 1u << 6;

// Slot indices (the order of MaterialGPU.slots).
constant uint kSlotBaseColor = 0, kSlotMetallicRoughness = 1, kSlotNormal = 2, kSlotOcclusion = 3, kSlotEmissive = 4;
constant uint kSlotClearcoat = 5, kSlotClearcoatRoughness = 6, kSlotClearcoatNormal = 7;
constant uint kSlotTransmission = 8, kSlotThickness = 9, kSlotSheenColor = 10, kSlotSheenRoughness = 11;
constant uint kSlotSpecular = 12, kSlotSpecularColor = 13;

// View modes (RenderSettings.ViewMode.shaderIndex).
constant uint kModeLit = 0, kModeClay = 1, kModeWireframe = 2, kModeNormals = 3, kModeBaseColor = 4;
constant uint kModeRoughness = 5, kModeMetallic = 6, kModeOcclusion = 7, kModeUVChecker = 8;

constant float kMinRoughness = 0.045f;

// MARK: Environment

/// The world direction as the environment (rotated about +Y by the settings' angle) sees it.
static float3 environmentDirection(constant FrameUniforms& f, float3 d) {
    return float3(f.rotationCos * d.x - f.rotationSin * d.z, d.y, f.rotationSin * d.x + f.rotationCos * d.z);
}

/// Prefiltered radiance along `d` at `mip` (mip i = GGX roughness i / (mips - 1)), times the intensity.
static float3 environmentRadiance(constant FrameUniforms& f, float3 d, float mip) {
    return f.specularCube.sample(f.environmentSampler, environmentDirection(f, d), level(mip)).rgb
        * f.environmentIntensity;
}

/// Irradiance / pi from the 9 SH coefficients (order Y00, Y1-1, Y10, Y11, Y2-2, Y2-1, Y20, Y21, Y22), times the
/// intensity; diffuse = albedo * this.
static float3 irradianceSH(constant FrameUniforms& f, float3 world) {
    float3 n = environmentDirection(f, world);
    float x = n.x, y = n.y, z = n.z;
    float3 r = f.sh[0].xyz * 0.282095f;
    r += f.sh[1].xyz * (0.488603f * y) + f.sh[2].xyz * (0.488603f * z) + f.sh[3].xyz * (0.488603f * x);
    r += f.sh[4].xyz * (1.092548f * x * y) + f.sh[5].xyz * (1.092548f * y * z);
    r += f.sh[6].xyz * (0.315392f * (3.0f * z * z - 1.0f));
    r += f.sh[7].xyz * (1.092548f * x * z) + f.sh[8].xyz * (0.546274f * (x * x - y * y));
    return max(r, 0.0f) * f.environmentIntensity;
}

static float3 srgbToLinear(float3 c) {
    return select(pow((c + 0.055f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);
}

// MARK: Background

struct BackgroundOut {
    float4 position [[position]];
    float2 ndc;
};

/// One triangle covering the screen.
vertex BackgroundOut backgroundVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    BackgroundOut out;
    out.position = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);
    out.ndc = p * 2.0f - 1.0f;
    return out;
}

fragment SceneOut backgroundFragment(BackgroundOut in [[stage_in]], constant FrameUniforms& frame [[buffer(2)]]) {
    // The camera ray through this pixel (reversed Z: depth 1 is the near plane, 0 the far plane).
    float4 world = frame.inverseViewProjection * float4(in.ndc, 0.5f, 1.0f);
    float3 dir = normalize(world.xyz / world.w - frame.cameraPosition.xyz);
    SurfaceData s;
    s.diffuse = float3(1.0f);
    s.normal = -dir;
    if (gbufOn) { s.motion = motionPixels(frame, float4(dir, 0.0f)); }
    if (frame.backgroundMode == 1u) { return sceneOut(frame.backgroundColor, s); }
    if (frame.backgroundMode == 2u) { return sceneOut(float4(0.0f), s); }
    float mip = clamp(frame.backgroundBlur, 0.0f, 1.0f) * (frame.specularMipCount - 1.0f);
    return sceneOut(float4(environmentRadiance(frame, dir, mip), 1.0f), s);
}

// MARK: Direct lighting

/// Interleaved gradient noise in 0...1 (a stable per-pixel rotation for the shadow taps).
static float interleavedGradientNoise(float2 pixel) {
    return fract(52.9829189f * fract(dot(pixel, float2(0.06711056f, 0.00583715f))));
}

/// Tap `k` of `count` on a unit disc (a golden-angle spiral), rotated by `rotation`.
static float2 diskTap(uint k, uint count, float rotation) {
    float r = sqrt((float(k) + 0.5f) / float(count));
    float a = float(k) * 2.39996323f + rotation;
    return float2(cos(a), sin(a)) * r;
}

/// Soft shadow (PCSS) of shadow-casting light layer `layer` at world position `p` with geometric normal `n`: 1 lit,
/// 0 shadowed. A 16-tap blocker search finds the average blocker depth, the penumbra width follows from the
/// receiver-blocker distance and the light's size, and a 32-tap PCF with hardware compare filters it. Outside the
/// shadow box the point is lit.
static float shadowVisibility(constant LightingGPU& L, uint layer, float tanSoftness, float3 p, float3 n, float2 pixel) {
    const float texel = L.shadowParams.x;
    const float box = L.shadowParams.y;
    const float range = L.shadowParams.z;
    float3 offsetP = p + n * (1.5f * texel * box);   // normal offset against acne
    float4 clip = L.shadowMatrix[layer] * float4(offsetP, 1.0f);
    float2 uv = float2(clip.x * 0.5f + 0.5f, 0.5f - clip.y * 0.5f);
    float zr = clip.z;
    if (any(uv < 0.0f) || any(uv > 1.0f) || zr > 1.0f || zr < 0.0f) { return 1.0f; }
    const float mapSize = 1.0f / texel;
    const float rotation = 6.2831853f * interleavedGradientNoise(pixel);
    const float bias = 1.5f * texel * box / range;   // about one and a half texels, in clip depth

    // Blocker search: radius from the light's size and the distance behind the model's near side.
    float front = max(zr * range - L.shadowParams.w, 0.0f);
    float searchRadius = clamp(tanSoftness * front / box, 2.0f * texel, 0.12f);
    float blockerSum = 0.0f;
    uint blockers = 0;
    for (uint k = 0; k < 16; ++k) {
        float2 tap = uv + diskTap(k, 16, rotation) * searchRadius;
        uint2 px = uint2(clamp(tap * mapSize, 0.0f, mapSize - 1.0f));
        float d = L.shadowMap.read(px, layer);
        if (d < zr - bias) { blockerSum += d; blockers += 1; }
    }
    if (blockers == 0) { return 1.0f; }
    float blocker = blockerSum / float(blockers);
    float penumbra = clamp((zr - blocker) * range * tanSoftness / box, 1.5f * texel, 0.15f);

    // 32 filter taps: 16 left visible grain in wide penumbrae on the ground.
    float lit = 0.0f;
    for (uint k = 0; k < 32; ++k) {
        float2 tap = uv + diskTap(k, 32, rotation + 1.7f) * penumbra;
        lit += L.shadowMap.sample_compare(L.shadowSampler, tap, layer, zr - bias, level(0));
    }
    return lit / 32.0f;
}

static float D_GGX(float NoH, float a) {
    float a2 = a * a;
    float f = (NoH * NoH) * (a2 - 1.0f) + 1.0f;
    return a2 / (M_PI_F * f * f);
}

static float V_SmithGGXCorrelated(float NoV, float NoL, float a) {
    float a2 = a * a;
    float ggxV = NoL * sqrt((NoV - a2 * NoV) * NoV + a2);
    float ggxL = NoV * sqrt((NoL - a2 * NoL) * NoL + a2);
    return 0.5f / max(ggxV + ggxL, 1e-5f);
}

/// Charlie sheen distribution (`a` = sheen roughness squared) and the Neubelt visibility.
static float D_Charlie(float NoH, float a) {
    float invA = 1.0f / max(a, 1e-3f);
    float sin2 = max(1.0f - NoH * NoH, 1e-4f);
    return (2.0f + invA) * pow(sin2, invA * 0.5f) / (2.0f * M_PI_F);
}

static float V_Neubelt(float NoV, float NoL) {
    return 1.0f / (4.0f * (NoL + NoV - NoL * NoV));
}

// MARK: Scene

struct VertexOut {
    float4 position [[position]];
    float3 worldPosition;
    float3 normal;
    float4 tangent;
    float4 uv;
    float4 color;
    uint draw [[flat]];
};

vertex VertexOut pbrVertex(uint vid [[vertex_id]],
                           uint draw [[base_instance]],
                           const device packed_float3* positions [[buffer(0)]],
                           const device VertexAttributes* attributes [[buffer(1)]],
                           constant FrameUniforms& frame [[buffer(2)]]) {
    VertexAttributes a = attributes[vid];
    float3 p = float3(positions[vid]);
    VertexOut out;
    out.position = frame.viewProjection * float4(p, 1.0f);
    out.worldPosition = p;
    out.normal = float3(a.normal);
    out.tangent = a.tangent;
    out.uv = float4(a.uv0, a.uv1);
    out.color = unpack_unorm4x8_to_float(a.color);
    out.draw = draw;
    return out;
}

static bool hasSlot(const device MaterialGPU& m, uint slot) {
    return (m.flags >> (16u + slot)) & 1u;
}

/// The slot's uv: the chosen set, through the KHR_texture_transform row.
static float2 slotUV(const device MaterialGPU& m, uint slot, float4 uv, const device TextureTransformGPU* xf) {
    const device TextureSlotGPU& s = m.slots[slot];
    float2 t = s.texCoord == 1u ? uv.zw : uv.xy;
    if (s.transform != 0u) {
        TextureTransformGPU x = xf[s.transform];
        t = (x.c0.xyz * t.x + x.c1.xyz * t.y + x.c2.xyz).xy;
    }
    return t;
}

static float4 sampleSlot(const device MaterialGPU& m, uint slot, float2 uv) {
    const device TextureSlotGPU& s = m.slots[slot];
    return s.tex.sample(s.smp, uv);
}

// MARK: Ray tracing

static uint pcgHash(uint v) {
    uint state = v * 747796405u + 2891336053u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

/// Two random numbers in 0...1 for (pixel, sample, ray kind): the R2 low-discrepancy sequence over the sample index,
/// shifted by a per-pixel, per-kind random offset (Cranley-Patterson), so the samples of one pixel are well spread and
/// neighbouring pixels are decorrelated.
static float2 rtRandom(float2 pixelPosition, uint sampleIndex, uint kind) {
    uint2 pixel = uint2(pixelPosition);
    uint h = pcgHash(pixel.x ^ pcgHash(pixel.y ^ pcgHash(kind + 1u)));
    float2 shift = float2(float(h & 0xFFFFu), float(h >> 16u)) * (1.0f / 65536.0f);
    float2 sequence = fract(float2(0.7548776662f, 0.5698402910f) * float(sampleIndex + 1u));
    return fract(shift + sequence);
}

/// An orthonormal frame around the unit vector n (Duff et al.).
static float3x3 basisAround(float3 n) {
    float sign = n.z >= 0.0f ? 1.0f : -1.0f;
    float a = -1.0f / (sign + n.z);
    float b = n.x * n.y * a;
    float3 t = float3(1.0f + sign * n.x * n.x * a, sign * b, -sign * n.x);
    float3 bt = float3(b, sign + n.y * n.y * a, -n.y);
    return float3x3(t, bt, n);
}

/// A direction uniformly distributed in the cone of tan(half angle) `tanAngle` around `axis`.
static float3 sampleCone(float3 axis, float tanAngle, float2 u) {
    if (tanAngle <= 0.0f) { return axis; }
    float cosMax = rsqrt(1.0f + tanAngle * tanAngle);
    float cosTheta = 1.0f - u.x * (1.0f - cosMax);
    float sinTheta = sqrt(max(1.0f - cosTheta * cosTheta, 0.0f));
    float phi = 2.0f * M_PI_F * u.y;
    return basisAround(axis) * float3(sinTheta * cos(phi), sinTheta * sin(phi), cosTheta);
}

/// A cosine-weighted direction in the hemisphere around n.
static float3 sampleCosine(float3 n, float2 u) {
    float r = sqrt(u.x);
    float phi = 2.0f * M_PI_F * u.y;
    return basisAround(n) * float3(r * cos(phi), r * sin(phi), sqrt(max(1.0f - u.x, 0.0f)));
}

/// A visible-normal GGX sample (Heitz 2018): the reflection of `V` about a half vector drawn from the distribution of
/// normals visible from V. `alpha` is roughness squared; the result may point below the surface (the caller checks).
static float3 sampleGGXReflection(float3 n, float3 V, float alpha, float2 u) {
    float3x3 frame = basisAround(n);
    float3 Ve = float3(dot(V, frame[0]), dot(V, frame[1]), dot(V, frame[2]));
    float3 Vh = normalize(float3(alpha * Ve.x, alpha * Ve.y, Ve.z));
    float lensq = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = lensq > 0.0f ? float3(-Vh.y, Vh.x, 0.0f) * rsqrt(lensq) : float3(1.0f, 0.0f, 0.0f);
    float3 T2 = cross(Vh, T1);
    float r = sqrt(u.x);
    float phi = 2.0f * M_PI_F * u.y;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s = 0.5f * (1.0f + Vh.z);
    t2 = (1.0f - s) * sqrt(max(1.0f - t1 * t1, 0.0f)) + s * t2;
    float3 Nh = t1 * T1 + t2 * T2 + sqrt(max(1.0f - t1 * t1 - t2 * t2, 0.0f)) * Vh;
    float3 Ne = normalize(float3(alpha * Nh.x, alpha * Nh.y, max(0.0f, Nh.z)));
    float3 H = frame * Ne;
    return reflect(-V, H);
}

/// Whether anything blocks the ray (any hit, no shading).
static bool rtOccluded(constant RayTracingGPU& rt, float3 origin, float3 direction, float maxDistance) {
    intersector<triangle_data> traversal;
    traversal.assume_geometry_type(geometry_type::triangle);
    traversal.accept_any_intersection(true);
    ray r(origin, direction, 0.0f, maxDistance);
    return traversal.intersect(r, rt.accel).type != intersection_type::none;
}

/// Visibility of a light (1 lit, 0 shadowed) from `origin` (already lifted off the surface): one shadow ray toward a
/// direction drawn uniformly from the light's disc.
static float rtShadow(constant RayTracingGPU& rt, float3 origin, float3 L, float tanSoftness, float2 pixel,
                      uint sampleIndex, uint lightIndex) {
    float3 dir = sampleCone(L, tanSoftness, rtRandom(pixel, sampleIndex, lightIndex));
    return rtOccluded(rt, origin, dir, 1e30f) ? 0.0f : 1.0f;
}

/// How much of the hemisphere around n is open within `distance`: 1 or 0 for one cosine-weighted ray (the average over
/// samples is the occlusion). `groundHeight` is the ground plane's height, NAN for none: a ray reaching it counts half.
static float rtOpenness(constant RayTracingGPU& rt, float3 origin, float3 n, float distance, float groundHeight,
                        float2 pixel, uint sampleIndex, uint kind) {
    float3 dir = sampleCosine(n, rtRandom(pixel, sampleIndex, kind));
    if (!isnan(groundHeight) && dir.y < 0.0f && origin.y > groundHeight) {
        // Half occluded: the floor blocks the sky but bounces some light back (no bounce lighting here), so a
        // full block turned the bottoms of models nearly black.
        if ((groundHeight - origin.y) / dir.y < distance) { return 0.5f; }
    }
    return rtOccluded(rt, origin, dir, distance) ? 0.0f : 1.0f;
}

/// The texture of `slot` at `uv`, level 0 (rays have no screen-space derivatives).
static float4 sampleSlotLevel0(const device MaterialGPU& m, uint slot, float2 uv) {
    const device TextureSlotGPU& s = m.slots[slot];
    return s.tex.sample(s.smp, uv, level(0));
}

/// A cheap shading of a reflection ray's hit: base colour × (SH irradiance + the lights unshadowed) + emissive. The
/// triangle comes from the index stream (the draw's first index + 3 × primitive), the attributes are interpolated with
/// the hit's barycentric coordinates, the material is the draw's.
static float3 rtShadeHit(constant FrameUniforms& frame, constant LightingGPU& lighting, constant RayTracingGPU& rt,
                         const device packed_float3* positions, const device VertexAttributes* attributes,
                         const device MaterialGPU* materials, const device DrawGPU* draws,
                         const device TextureTransformGPU* transforms, uint geometry, uint primitive, float2 bc,
                         float3 rayDirection) {
    const DrawGPU draw = draws[geometry];
    const uint first = draw.firstIndex + 3u * primitive;
    const uint3 index = uint3(rt.indices[first], rt.indices[first + 1u], rt.indices[first + 2u]);
    const float3 w = float3(1.0f - bc.x - bc.y, bc.x, bc.y);
    const VertexAttributes a0 = attributes[index.x], a1 = attributes[index.y], a2 = attributes[index.z];

    float3 ng = normalize(cross(float3(positions[index.y]) - float3(positions[index.x]),
                                float3(positions[index.z]) - float3(positions[index.x])));
    if (dot(ng, rayDirection) > 0.0f) { ng = -ng; }   // the side the ray arrived on
    float3 n = normalize(float3(a0.normal) * w.x + float3(a1.normal) * w.y + float3(a2.normal) * w.z);
    if (dot(n, ng) < 0.0f) { n = -n; }
    const float4 uv = float4(a0.uv0 * w.x + a1.uv0 * w.y + a2.uv0 * w.z, a0.uv1 * w.x + a1.uv1 * w.y + a2.uv1 * w.z);
    const float4 color = unpack_unorm4x8_to_float(a0.color) * w.x + unpack_unorm4x8_to_float(a1.color) * w.y
        + unpack_unorm4x8_to_float(a2.color) * w.z;

    const device MaterialGPU& m = materials[draw.material];
    float4 base = m.baseColorFactor * color;
    if (hasSlot(m, kSlotBaseColor)) {
        base *= sampleSlotLevel0(m, kSlotBaseColor, slotUV(m, kSlotBaseColor, uv, transforms));
    }
    if (m.flags & kUnlit) { return base.rgb; }
    float3 emissive = m.emissive.rgb * m.emissive.w;
    if (hasSlot(m, kSlotEmissive)) {
        emissive *= sampleSlotLevel0(m, kSlotEmissive, slotUV(m, kSlotEmissive, uv, transforms)).rgb;
    }
    float3 light = irradianceSH(frame, n);
    if (lighting.litModes != 0u) {
        for (uint i = 0; i < lighting.lightCount; ++i) {
            const LightGPU l = lighting.lights[i];
            light += l.radianceLayer.xyz * saturate(dot(n, l.directionTan.xyz));
        }
    }
    return base.rgb * light + emissive;
}

/// The tangent frame (T, B, N), all unflipped. Uses the vertex tangent when it has one (w != 0); otherwise the
/// derivative frame of the glTF Sample Viewer (T = dP/du from screen-space derivatives of position and uv,
/// B = N x T, so green points to the top of the image).
static float3x3 tangentFrame(float3 ng, float4 vertexTangent, float3 position, float2 uv) {
    float3 t;
    float handed = 1.0f;
    if (vertexTangent.w != 0.0f) {
        t = vertexTangent.xyz;
        handed = vertexTangent.w < 0.0f ? -1.0f : 1.0f;
    } else {
        float3 dpx = dfdx(position), dpy = dfdy(position);
        float2 dux = dfdx(uv), duy = dfdy(uv);
        float det = dux.x * duy.y - duy.x * dux.y;
        t = (duy.y * dpx - dux.y * dpy) / (fabs(det) < 1e-20f ? 1e-20f : det);
        if (dot(t, t) < 1e-20f) {
            t = abs(ng.y) < 0.99f ? cross(float3(0.0f, 1.0f, 0.0f), ng) : float3(1.0f, 0.0f, 0.0f);
        }
    }
    t = normalize(t - ng * dot(ng, t));
    float3 b = cross(ng, t) * handed;
    return float3x3(t, b, ng);
}

static float3 maxComponent3(float3 v) { return float3(max(v.x, max(v.y, v.z))); }

/// Shades one fragment and fills `sd` with what the G-buffer needs (zeros in the debug views). A plain function so the
/// early returns below stay as they were; `pbrFragment` wraps it into the scene output.
static float4 pbrShade(VertexOut in,
                       float3 bary,
                       bool frontFacing,
                       constant FrameUniforms& frame,
                       const device MaterialGPU* materials,
                       const device DrawGPU* draws,
                       const device TextureTransformGPU* transforms,
                       const device packed_float3* positions,
                       const device VertexAttributes* attributes,
                       constant LightingBlock& block,
                       thread SurfaceData& sd) {
    constant LightingGPU& lighting = block.lighting;
    constant RayTracingGPU& rt = block.rt;
    const device MaterialGPU& m = materials[draws[in.draw].material];
    const uint mode = frame.viewMode;
    const bool clay = mode == kModeClay || mode == kModeWireframe;

    // Base colour and alpha.
    float4 base = m.baseColorFactor * in.color;
    if (hasSlot(m, kSlotBaseColor)) {
        base *= sampleSlot(m, kSlotBaseColor, slotUV(m, kSlotBaseColor, in.uv, transforms));
    }
    if ((m.flags & kAlphaMask) && base.a < m.alphaCutoff) { discard_fragment(); }
    float alpha = ((m.flags & kAlphaBlend) && !clay) ? base.a : 1.0f;
    if ((m.flags & kUnlit) && mode == kModeLit) {
        sd.diffuse = base.rgb;
        sd.normal = normalize(in.normal) * (frontFacing ? 1.0f : -1.0f);
        if (gbufOn) { sd.motion = motionPixels(frame, float4(in.worldPosition, 1.0f)); }
        return float4(base.rgb * alpha, alpha);
    }

    // Metallic and roughness (perceptual).
    float metallic = m.metallic, rough = m.roughness;
    if (hasSlot(m, kSlotMetallicRoughness)) {
        float4 t = sampleSlot(m, kSlotMetallicRoughness, slotUV(m, kSlotMetallicRoughness, in.uv, transforms));
        rough *= t.g;
        metallic *= t.b;
    }
    metallic = saturate(metallic);
    rough = clamp(rough, kMinRoughness, 1.0f);
    float3 baseColor = base.rgb;

    // Normals. Back faces of double-sided materials flip the whole frame.
    float3 ngRaw = normalize(in.normal);
    float flip = frontFacing ? 1.0f : -1.0f;
    float3 ng = ngRaw * flip;
    float3 n = ng;
    if (!clay && hasSlot(m, kSlotNormal)) {
        float2 uv = slotUV(m, kSlotNormal, in.uv, transforms);
        float3 ts = sampleSlot(m, kSlotNormal, uv).xyz * 2.0f - 1.0f;
        ts.xy *= m.normalScale;
        float3x3 tbn = tangentFrame(ngRaw, in.tangent, in.worldPosition, uv);
        n = normalize((tbn[0] * ts.x + tbn[1] * ts.y + tbn[2] * ts.z) * flip);
    }

    // Occlusion (texture R) with strength.
    float ao = 1.0f;
    if (!clay && hasSlot(m, kSlotOcclusion)) {
        ao = 1.0f + m.occlusionStrength * (sampleSlot(m, kSlotOcclusion, slotUV(m, kSlotOcclusion, in.uv, transforms)).r - 1.0f);
    }

    sd.normal = n;
    if (gbufOn) { sd.motion = motionPixels(frame, float4(in.worldPosition, 1.0f)); }

    // Debug views output their value on its own; the tone-map pass leaves them untouched. Colours are linear (the
    // sRGB target encodes them as the artist saw them); data (normals, scalars, checker) is written so the 8-bit
    // pixel equals value * 255.
    if (mode >= kModeNormals) { sd = SurfaceData(); }   // nothing meaningful for the denoiser here
    if (mode == kModeNormals) { return float4(srgbToLinear(n * 0.5f + 0.5f), 1.0f); }
    if (mode == kModeBaseColor) { return float4(baseColor * alpha, alpha); }
    if (mode == kModeRoughness) { return float4(srgbToLinear(float3(rough)), 1.0f); }
    if (mode == kModeMetallic) { return float4(srgbToLinear(float3(metallic)), 1.0f); }
    if (mode == kModeOcclusion) { return float4(srgbToLinear(float3(ao)), 1.0f); }
    if (mode == kModeUVChecker) {
        float2 g = floor(in.uv.xy * 8.0f);
        float grey = fmod(g.x + g.y, 2.0f) < 1.0f ? 0.2f : 0.8f;
        float3 c = mix(float3(grey), float3(fract(in.uv.xy), 0.0f), 0.2f);
        return float4(srgbToLinear(c), 1.0f);
    }

    // Clay replaces the material: matte mid grey, no textures.
    float ior = m.ior;
    float specularWeight = m.specular.w;
    float3 specularColor = m.specular.rgb;
    float3 emissive = float3(0.0f);
    bool coat = false, sheen = false;
    float transmission = 0.0f;
    if (clay) {
        baseColor = float3(0.8f);
        rough = 0.7f;
        metallic = 0.0f;
        ior = 1.5f;
        specularWeight = 1.0f;
        specularColor = float3(1.0f);
    } else {
        if (hasSlot(m, kSlotSpecular)) {
            specularWeight *= sampleSlot(m, kSlotSpecular, slotUV(m, kSlotSpecular, in.uv, transforms)).a;
        }
        if (hasSlot(m, kSlotSpecularColor)) {
            specularColor *= sampleSlot(m, kSlotSpecularColor, slotUV(m, kSlotSpecularColor, in.uv, transforms)).rgb;
        }
        emissive = m.emissive.rgb * m.emissive.w;
        if (hasSlot(m, kSlotEmissive)) {
            emissive *= sampleSlot(m, kSlotEmissive, slotUV(m, kSlotEmissive, in.uv, transforms)).rgb;
        }
        coat = (m.flags & kHasClearcoat) != 0u;
        sheen = (m.flags & kHasSheen) != 0u;
        if (m.flags & kHasTransmission) {
            transmission = m.transmission;
            if (hasSlot(m, kSlotTransmission)) {
                transmission *= sampleSlot(m, kSlotTransmission, slotUV(m, kSlotTransmission, in.uv, transforms)).r;
            }
        }
    }

    // KHR_materials_specular / ior: F0 and F90.
    float f0Dielectric = (ior - 1.0f) / (ior + 1.0f);
    f0Dielectric *= f0Dielectric;
    float3 F0 = mix(min(f0Dielectric * specularColor, 1.0f) * specularWeight, baseColor, metallic);
    float F90 = mix(specularWeight, 1.0f, metallic);

    float3 V = normalize(frame.cameraPosition.xyz - in.worldPosition);
    float NoV = clamp(dot(n, V), 1e-4f, 1.0f);
    float3 R = reflect(-V, n);
    const float lastMip = frame.specularMipCount - 1.0f;

    // Split-sum specular with Fdez-Aguera multi-scatter compensation.
    float2 ab = frame.brdfLUT.sample(frame.environmentSampler, float2(NoV, rough)).rg;
    float3 FssEss = F0 * ab.x + F90 * ab.y;
    float Ems = 1.0f - (ab.x + ab.y);
    float3 Favg = F0 + (1.0f - F0) / 21.0f;
    float3 FmsEms = Ems * FssEss * Favg / (1.0f - Favg * Ems);
    float3 specularEnergy = FssEss + FmsEms;
    sd.diffuse = baseColor * (1.0f - metallic) * (1.0f - saturate(transmission));
    sd.specular = FssEss;
    sd.roughness = rough;   // after clay's override

    // Ray tracing (flags 0 for raster frames and the other view modes). Rays start a little off the surface along
    // the geometric normal. AO: one cosine-weighted ray; it darkens the environment's diffuse and, where the
    // reflection is not traced, its specular. Reflections: one GGX-sampled ray on glossy surfaces.
    float rtOcclusion = 1.0f;
    float tracedWeight = 0.0f;
    float3 tracedRadiance = float3(0.0f);
    float3 rayOrigin = in.worldPosition + ng * (rtOn ? rt.rayEpsilon : 0.0f);
    if (rtOn && lighting.litModes != 0u) {
        if (rt.flags & kRTAmbientOcclusion) {
            float groundHeight = lighting.groundEnabled != 0u ? lighting.ground.x : NAN;
            rtOcclusion = rtOpenness(rt, rayOrigin, n, rt.aoDistance, groundHeight, in.position.xy, frame.sampleIndex, 4u);
        }
        if ((rt.flags & kRTReflections) && rough < rt.reflectionMaxRoughness) {
            tracedWeight = 1.0f - smoothstep(rt.reflectionMaxRoughness - 0.15f, rt.reflectionMaxRoughness, rough);
            float3 L = sampleGGXReflection(n, V, rough * rough, rtRandom(in.position.xy, frame.sampleIndex, 5u));
            if (dot(L, ng) <= 0.0f) {
                tracedRadiance = environmentRadiance(frame, R, rough * lastMip);   // below the surface: the lookup
            } else {
                intersector<triangle_data> traversal;
                traversal.assume_geometry_type(geometry_type::triangle);
                ray r(rayOrigin, L, 0.0f, INFINITY);
                auto hit = traversal.intersect(r, rt.accel);
                sd.hitDistance = hit.type == intersection_type::triangle ? hit.distance : kMissDistance;
                if (hit.type == intersection_type::triangle) {
                    tracedRadiance = rtShadeHit(frame, lighting, rt, positions, attributes, materials, draws, transforms,
                                                hit.geometry_id, hit.primitive_id, hit.triangle_barycentric_coord, L);
                } else {
                    // A miss sees the prefiltered environment at the surface's roughness, like the lookup: a sample
                    // through a narrow lobe into a bright lamp's mip 0 would be a firefly.
                    tracedRadiance = environmentRadiance(frame, L, rough * lastMip);
                }
                tracedRadiance = min(tracedRadiance, float3(8.0f));
            }
        }
    }
    // Specular occlusion from the occlusion texture (Lagarde), and from the traced AO where reflections aren't traced.
    float specularAO = mix(min(ao, rtOcclusion), ao, tracedWeight);
    float specularOcclusion = saturate(pow(NoV + specularAO, exp2(-16.0f * rough - 1.0f)) - 1.0f + specularAO);
    float3 environmentSpecular = mix(environmentRadiance(frame, R, rough * lastMip), tracedRadiance, tracedWeight);
    float3 specular = environmentSpecular * specularEnergy * specularOcclusion;

    // Diffuse: SH irradiance, with the share left after specular. Transmission replaces its share of the dielectric
    // diffuse by the environment seen along the refracted ray (thin walled when thickness is 0), tinted by the base
    // colour and absorbed by the volume (Beer-Lambert).
    float3 diffuse = baseColor * irradianceSH(frame, n) * ao * rtOcclusion;
    if (transmission > 0.0f) {
        float thickness = m.thickness;
        if (hasSlot(m, kSlotThickness)) {
            thickness *= sampleSlot(m, kSlotThickness, slotUV(m, kSlotThickness, in.uv, transforms)).g;
        }
        float3 through = -V;
        if (thickness > 0.0f) {
            float3 refracted = refract(-V, n, 1.0f / ior);
            if (dot(refracted, refracted) > 0.0f) { through = normalize(refracted); }
        }
        float transmissionRoughness = rough * clamp(ior * 2.0f - 2.0f, 0.0f, 1.0f);
        float3 transmitted = baseColor * environmentRadiance(frame, through, transmissionRoughness * lastMip);
        if (m.attenuation.w > 0.0f && thickness > 0.0f) {
            float3 coefficient = -log(max(m.attenuation.rgb, 1e-4f)) / m.attenuation.w;
            transmitted *= exp(-coefficient * thickness);
        }
        diffuse = mix(diffuse, transmitted, saturate(transmission));
    }
    float3 color = diffuse * (1.0f - metallic) * (1.0f - specularEnergy) + specular + emissive;

    // What the sheen and coat blocks below decide, kept for the direct lights.
    float3 sheenColor = float3(0.0f);
    float sheenRoughness = 0.0f;
    float sheenAtten = 1.0f;
    float coatFactor = 0.0f, coatRoughness = 0.0f, coatAtten = 1.0f;
    float3 nc = ng;
    float NoVc = NoV;

    // Sheen: Charlie IBL approximation (the cube at the sheen roughness, scaled by the LUT's directional albedo),
    // darkening what is below by the albedo the sheen takes.
    if (sheen) {
        sheenColor = m.sheen.rgb;
        if (hasSlot(m, kSlotSheenColor)) {
            sheenColor *= sampleSlot(m, kSlotSheenColor, slotUV(m, kSlotSheenColor, in.uv, transforms)).rgb;
        }
        sheenRoughness = m.sheen.w;
        if (hasSlot(m, kSlotSheenRoughness)) {
            sheenRoughness *= sampleSlot(m, kSlotSheenRoughness, slotUV(m, kSlotSheenRoughness, in.uv, transforms)).a;
        }
        sheenRoughness = clamp(sheenRoughness, kMinRoughness, 1.0f);
        float albedo = frame.brdfLUT.sample(frame.environmentSampler, float2(NoV, sheenRoughness)).b;
        sheenAtten = 1.0f - maxComponent3(sheenColor).x * albedo;
        color = color * sheenAtten
            + environmentRadiance(frame, R, sheenRoughness * lastMip) * sheenColor * albedo;
    }

    // Clearcoat: a second GGX lobe (F0 0.04) on the coat normal over everything below.
    if (coat) {
        coatFactor = m.clearcoat;
        if (hasSlot(m, kSlotClearcoat)) {
            coatFactor *= sampleSlot(m, kSlotClearcoat, slotUV(m, kSlotClearcoat, in.uv, transforms)).r;
        }
        coatRoughness = m.clearcoatRoughness;
        if (hasSlot(m, kSlotClearcoatRoughness)) {
            coatRoughness *= sampleSlot(m, kSlotClearcoatRoughness, slotUV(m, kSlotClearcoatRoughness, in.uv, transforms)).g;
        }
        coatRoughness = clamp(coatRoughness, kMinRoughness, 1.0f);
        if (hasSlot(m, kSlotClearcoatNormal)) {
            float2 uv = slotUV(m, kSlotClearcoatNormal, in.uv, transforms);
            float3 ts = sampleSlot(m, kSlotClearcoatNormal, uv).xyz * 2.0f - 1.0f;
            float3x3 tbn = tangentFrame(ngRaw, in.tangent, in.worldPosition, uv);
            nc = normalize((tbn[0] * ts.x + tbn[1] * ts.y + tbn[2] * ts.z) * flip);
        }
        NoVc = clamp(dot(nc, V), 1e-4f, 1.0f);
        float2 abc = frame.brdfLUT.sample(frame.environmentSampler, float2(NoVc, coatRoughness)).rg;
        float fresnelCoat = 0.04f + 0.96f * pow(1.0f - NoVc, 5.0f);
        float3 coatSpecular = environmentRadiance(frame, reflect(-V, nc), coatRoughness * lastMip)
            * (0.04f * abc.x + abc.y);
        coatAtten = 1.0f - coatFactor * fresnelCoat;
        color = color * coatAtten + coatSpecular * coatFactor;
    }

    // Direct lights on top of the environment: Lambert diffuse (intensity 1 on a white matte surface facing the light
    // gives 1.0, with the weighting the IBL diffuse uses), GGX specular (widened by the light's size), a clearcoat
    // GGX lobe and a Charlie sheen lobe, each scaled by the PCSS shadow. No direct transmission.
    if (lighting.litModes != 0u && lighting.lightCount > 0u) {
        const float alpha0 = rough * rough;
        const float coatAlpha0 = coatRoughness * coatRoughness;
        const float sheenAlpha = sheenRoughness * sheenRoughness;
        const float3 diffuseWeight = baseColor * (1.0f - metallic) * (1.0f - specularEnergy)
            * (1.0f - saturate(transmission));
        float3 directBase = float3(0.0f), directSheen = float3(0.0f), directCoat = float3(0.0f);
        for (uint i = 0; i < lighting.lightCount; ++i) {
            const LightGPU light = lighting.lights[i];
            const float3 L = light.directionTan.xyz;
            const float tanSoftness = light.directionTan.w;
            const float3 radiance = light.radianceLayer.xyz;
            const float NoL = saturate(dot(n, L));
            const float NoLc = coat ? saturate(dot(nc, L)) : 0.0f;
            if (max(NoL, NoLc) <= 0.0f) { continue; }
            float visibility = 1.0f;
            if (light.radianceLayer.w >= 0.0f) {
                if (rtOn && (rt.flags & kRTShadows)) {
                    visibility = rtShadow(rt, rayOrigin, L, tanSoftness, in.position.xy, frame.sampleIndex, i);
                } else {
                    visibility = shadowVisibility(lighting, uint(light.radianceLayer.w), tanSoftness, in.worldPosition,
                                                  ng, in.position.xy);
                }
            }
            const float3 lit = radiance * visibility;
            const float3 H = normalize(L + V);
            const float VoH = saturate(dot(V, H));
            const float fresnel = pow(1.0f - VoH, 5.0f);
            if (NoL > 0.0f) {
                const float NoH = saturate(dot(n, H));
                const float a = saturate(alpha0 + 0.5f * tanSoftness);
                const float3 F = F0 + (float3(F90) - F0) * fresnel;
                const float3 spec = F * (D_GGX(NoH, a) * V_SmithGGXCorrelated(NoV, NoL, a) * M_PI_F);
                directBase += (diffuseWeight + spec) * lit * NoL;
                if (sheen) {
                    directSheen += sheenColor * (D_Charlie(NoH, sheenAlpha) * V_Neubelt(NoV, NoL) * M_PI_F) * lit * NoL;
                }
            }
            if (NoLc > 0.0f) {
                const float NoHc = saturate(dot(nc, H));
                const float a = saturate(coatAlpha0 + 0.5f * tanSoftness);
                const float Fc = 0.04f + 0.96f * fresnel;
                directCoat += lit * (coatFactor * Fc * D_GGX(NoHc, a) * V_SmithGGXCorrelated(NoVc, NoLc, a)
                                     * M_PI_F * NoLc);
            }
        }
        color += (directBase * sheenAtten + directSheen) * coatAtten + directCoat;
    }

    // Wireframe: clay with the triangle edges, about one pixel wide. Quad pairs leave out each quad's diagonal (the
    // edge opposite corner 1, where bary.y is 0).
    if (mode == kModeWireframe) {
        float3 w = smoothstep(float3(0.0f), fwidth(bary), bary);
        const bool quads = (draws[in.draw].flags & kDrawQuadEdges) != 0u;
        float edge = 1.0f - min(w.x, min(quads ? 1.0f : w.y, w.z));
        color = mix(color, float3(0.05f), edge * 0.9f);
    }
    return float4(color * alpha, alpha);
}

fragment SceneOut pbrFragment(VertexOut in [[stage_in]],
                              float3 bary [[barycentric_coord]],
                              bool frontFacing [[front_facing]],
                              constant FrameUniforms& frame [[buffer(2)]],
                              const device MaterialGPU* materials [[buffer(3)]],
                              const device DrawGPU* draws [[buffer(4)]],
                              const device TextureTransformGPU* transforms [[buffer(5)]],
                              const device packed_float3* positions [[buffer(0)]],
                              const device VertexAttributes* attributes [[buffer(1)]],
                              constant LightingBlock& block [[buffer(9)]]) {
    SurfaceData sd;
    float4 color = pbrShade(in, bary, frontFacing, frame, materials, draws, transforms, positions, attributes, block,
                            sd);
    return sceneOut(color, sd);
}

// MARK: Meshlets

// The mesh-shader path of the opaque draws: an object threadgroup tests 32 meshlets against the view frustum and their
// back-face cones and launches one mesh threadgroup per visible meshlet; the mesh threadgroup emits its vertices (the
// same outputs as `pbrVertex`) and triangles for `pbrFragment`.

// Mirrors `MeshletGPU` in GPU/Meshlets.swift.
struct MeshletGPU {
    float4 sphere;                      // centre xyz (model space), radius w
    float4 cone;                        // unit axis xyz, cutoff w (> 1: never culled by the cone)
    uint vertexOffset;
    uint triangleOffset;
    ushort vertexCount;
    ushort triangleCount;
    uint draw;
};
static_assert(sizeof(MeshletGPU) == 48, "MeshletGPU must match Swift's 48 bytes");

// Mirrors `MeshletRangeGPU` in GPU/ShaderTypes.swift: the meshlets one mesh draw covers.
struct MeshletRange {
    uint first;
    uint count;
};

constant uint kMeshletsPerObjectGroup = 32;    // one SIMD-group

struct MeshletPayload {
    uint meshlets[kMeshletsPerObjectGroup];
};

/// The frustum and cone test (the same as `MeshletCulling.visible` in Swift): visible unless the bounding sphere is
/// outside a plane of the reversed-Z view-projection, or every triangle faces away from the camera.
static bool meshletVisible(MeshletGPU m, constant FrameUniforms& frame) {
    float4x4 vp = frame.viewProjection;
    float4 r0 = float4(vp[0][0], vp[1][0], vp[2][0], vp[3][0]);
    float4 r1 = float4(vp[0][1], vp[1][1], vp[2][1], vp[3][1]);
    float4 r2 = float4(vp[0][2], vp[1][2], vp[2][2], vp[3][2]);
    float4 r3 = float4(vp[0][3], vp[1][3], vp[2][3], vp[3][3]);
    float4 planes[6] = { r3 + r0, r3 - r0, r3 + r1, r3 - r1, r3 - r2, r2 };
    float3 c = m.sphere.xyz;
    float r = m.sphere.w;
    for (int i = 0; i < 6; i++) {
        if (dot(planes[i].xyz, c) + planes[i].w < -r * length(planes[i].xyz)) { return false; }
    }
    if (m.cone.w <= 1.0f) {
        float3 v = c - frame.cameraPosition.xyz;
        if (dot(v, m.cone.xyz) >= m.cone.w * length(v) + r) { return false; }
    }
    return true;
}

[[object]] void meshletObject(object_data MeshletPayload& payload [[payload]],
                              mesh_grid_properties grid,
                              uint tid [[thread_index_in_threadgroup]],
                              uint group [[threadgroup_position_in_grid]],
                              constant FrameUniforms& frame [[buffer(2)]],
                              const device MeshletGPU* meshlets [[buffer(10)]],
                              constant MeshletRange& range [[buffer(13)]]) {
    uint i = group * kMeshletsPerObjectGroup + tid;
    bool visible = i < range.count && meshletVisible(meshlets[range.first + i], frame);
    uint slot = simd_prefix_exclusive_sum(uint(visible));
    if (visible) { payload.meshlets[slot] = range.first + i; }
    uint total = simd_sum(uint(visible));
    if (tid == 0) { grid.set_threadgroups_per_grid(uint3(total, 1, 1)); }
}

using MeshletMesh = metal::mesh<VertexOut, void, 64, 124, metal::topology::triangle>;

[[mesh]] void meshletMesh(MeshletMesh output,
                          const object_data MeshletPayload& payload [[payload]],
                          uint tid [[thread_index_in_threadgroup]],
                          uint group [[threadgroup_position_in_grid]],
                          const device packed_float3* positions [[buffer(0)]],
                          const device VertexAttributes* attributes [[buffer(1)]],
                          constant FrameUniforms& frame [[buffer(2)]],
                          const device MeshletGPU* meshlets [[buffer(10)]],
                          const device uint* meshletVertices [[buffer(11)]],
                          const device uint* meshletTriangles [[buffer(12)]]) {
    MeshletGPU m = meshlets[payload.meshlets[group]];
    if (tid == 0) { output.set_primitive_count(m.triangleCount); }
    if (tid < m.vertexCount) {
        uint vid = meshletVertices[m.vertexOffset + tid];
        VertexAttributes a = attributes[vid];
        float3 p = float3(positions[vid]);
        VertexOut out;
        out.position = frame.viewProjection * float4(p, 1.0f);
        out.worldPosition = p;
        out.normal = float3(a.normal);
        out.tangent = a.tangent;
        out.uv = float4(a.uv0, a.uv1);
        out.color = unpack_unorm4x8_to_float(a.color);
        out.draw = m.draw;
        output.set_vertex(tid, out);
    }
    if (tid < m.triangleCount) {
        uint packed = meshletTriangles[m.triangleOffset + tid];
        output.set_index(tid * 3 + 0, packed & 0xffu);
        output.set_index(tid * 3 + 1, (packed >> 8) & 0xffu);
        output.set_index(tid * 3 + 2, (packed >> 16) & 0xffu);
    }
}

// MARK: Markers

struct MarkerOut {
    float4 position [[position]];
    float3 color;
    float3 world;
    float3 center;
};

/// One instanced draw of the marker sphere (buffer 6: the unit icosphere's positions, buffer 7: the instance table).
vertex MarkerOut markerVertex(uint vid [[vertex_id]],
                              uint instance [[instance_id]],
                              const device packed_float3* sphere [[buffer(6)]],
                              const device MarkerGPU* markers [[buffer(7)]],
                              constant FrameUniforms& frame [[buffer(2)]]) {
    MarkerGPU m = markers[instance];
    float3 p = float3(m.center) + float3(sphere[vid]) * m.radius;
    MarkerOut out;
    out.position = frame.viewProjection * float4(p, 1.0f);
    out.color = m.color.rgb;
    out.world = p;
    out.center = float3(m.center);
    return out;
}

/// Unlit: the marker's HDR colour as is (before exposure and tone mapping; not scaled by the environment).
fragment SceneOut markerFragment(MarkerOut in [[stage_in]], constant FrameUniforms& frame [[buffer(2)]]) {
    SurfaceData sd;
    sd.diffuse = in.color;
    sd.normal = normalize(in.world - in.center);
    if (gbufOn) { sd.motion = motionPixels(frame, float4(in.world, 1.0f)); }
    return sceneOut(float4(in.color, 1.0f), sd);
}

// MARK: Lines

struct LineOut {
    float4 position [[position]];
    float4 color;
};

/// How far a line's depth is pulled toward the camera, as a fraction of its depth value (reversed Z: nearer is
/// larger), so lines lying on the surface (or a chord a little under it) don't z-fight with it.
constant float kLineDepthBias = 1.0e-3f;

/// One instanced draw of every line segment, 6 vertices (two triangles) each. The segment is clipped to the near
/// plane, projected, and widened to `width` pixels perpendicular to its screen direction (with a half-width cap at
/// both ends, so joints close up). A segment wholly behind the camera collapses to nothing.
vertex LineOut lineVertex(uint vid [[vertex_id]],
                          uint instance [[instance_id]],
                          const device LineGPU* lines [[buffer(14)]],
                          constant LineParamsGPU& params [[buffer(15)]],
                          constant FrameUniforms& frame [[buffer(2)]]) {
    LineGPU l = lines[instance];
    float4 ca = frame.viewProjection * float4(float3(l.a), 1.0f);
    float4 cb = frame.viewProjection * float4(float3(l.b), 1.0f);
    LineOut out;
    out.color = unpack_unorm4x8_to_float(l.color);
    // Inside the near plane (reversed Z: ndc depth <= 1) and in front of the camera (w > 0).
    float da = min(ca.w - ca.z, ca.w), db = min(cb.w - cb.z, cb.w);
    if (da < 0.0f && db < 0.0f) {
        out.position = float4(0.0f, 0.0f, 2.0f, 1.0f);   // outside the clip volume
        return out;
    }
    if (da < 0.0f) { ca = mix(ca, cb, da / (da - db)); }
    else if (db < 0.0f) { cb = mix(cb, ca, db / (db - da)); }
    // Corner: end (a or b) and side.
    uint corner = (vid == 0u) ? 0u : (vid == 1u || vid == 4u) ? 1u : (vid == 2u || vid == 3u) ? 2u : 3u;
    bool atB = corner >= 2u;
    float side = (corner & 1u) == 0u ? -1.0f : 1.0f;
    float2 hv = params.viewport * 0.5f;
    float2 sa = ca.xy / ca.w * hv, sb = cb.xy / cb.w * hv;
    float2 d = sb - sa;
    float len = length(d);
    d = len > 1.0e-4f ? d / len : float2(1.0f, 0.0f);
    float2 n = float2(-d.y, d.x);
    float4 c = atB ? cb : ca;
    float2 s = (atB ? sb : sa) + (n * side + d * (atB ? 1.0f : -1.0f)) * (params.width * 0.5f);
    float z = c.z + c.z * kLineDepthBias;
    out.position = float4(s / hv * c.w, z, c.w);
    return out;
}

/// Unlit linear colour, premultiplied for the blend.
fragment SceneOut lineFragment(LineOut in [[stage_in]]) {
    SurfaceData sd;
    return sceneOut(float4(in.color.rgb * in.color.a, in.color.a), sd);
}

/// The hidden parts of an x-ray overlay: dimmer.
fragment SceneOut lineXrayFragment(LineOut in [[stage_in]]) {
    SurfaceData sd;
    float a = in.color.a * 0.35f;
    return sceneOut(float4(in.color.rgb * a, a), sd);
}

// MARK: Ground

struct GroundOut {
    float4 position [[position]];
    float3 world;
};

/// The shadow catcher's quad on the ground plane (buffer 9: plane height, fade radius, and the centre from the contact
/// map's placement), as a triangle strip generated from the vertex id.
vertex GroundOut groundVertex(uint vid [[vertex_id]],
                              constant FrameUniforms& frame [[buffer(2)]],
                              constant LightingGPU& lighting [[buffer(9)]]) {
    float2 c = float2(vid & 1u, vid >> 1) * 2.0f - 1.0f;
    float2 centre = lighting.contactRect.xy + 0.5f / lighting.contactRect.z;
    float radius = lighting.ground.y;
    float3 world = float3(centre.x + c.x * radius, lighting.ground.x, centre.y + c.y * radius);
    GroundOut out;
    out.position = frame.viewProjection * float4(world, 1.0f);
    out.world = world;
    return out;
}

/// Only darkens what is behind it: black with alpha = the lights' shadows (weighted by how much each light
/// contributes) combined with the contact shadow, faded out toward the plane's edge. Draws nothing from below.
fragment SceneOut groundFragment(GroundOut in [[stage_in]],
                               constant FrameUniforms& frame [[buffer(2)]],
                               constant LightingBlock& block [[buffer(9)]]) {
    constant LightingGPU& lighting = block.lighting;
    constant RayTracingGPU& rt = block.rt;
    if (frame.cameraPosition.y < lighting.ground.x) { discard_fragment(); }
    float2 centre = lighting.contactRect.xy + 0.5f / lighting.contactRect.z;
    float distance = length(in.world.xz - centre) / lighting.ground.y;
    float fade = 1.0f - smoothstep(0.35f, 1.0f, distance);
    if (fade <= 0.0f) { discard_fragment(); }

    float total = 0.0f, shadowed = 0.0f;
    for (uint i = 0; i < lighting.lightCount; ++i) {
        const LightGPU light = lighting.lights[i];
        float lum = dot(light.radianceLayer.xyz, float3(0.2126f, 0.7152f, 0.0722f));
        total += lum;
        if (light.radianceLayer.w >= 0.0f) {
            float visibility;
            if (rtOn && !gbufOn && (rt.flags & kRTShadows)) {
                // Traced: a ray from just above the plane toward the light's disc.
                visibility = rtShadow(rt, in.world + float3(0.0f, rt.rayEpsilon, 0.0f), light.directionTan.xyz,
                                      light.directionTan.w, in.position.xy, frame.sampleIndex, i);
            } else {
                visibility = shadowVisibility(lighting, uint(light.radianceLayer.w), light.directionTan.w, in.world,
                                              float3(0.0f, 1.0f, 0.0f), in.position.xy);
            }
            shadowed += (1.0f - visibility) * lum;
        }
    }
    float directional = total > 0.0f ? shadowed / total : 0.0f;
    float2 uv = (in.world.xz - lighting.contactRect.xy) * lighting.contactRect.z;
    // The contact shadow stays the blurred contact map even when ray tracing: traced upward rays needed far more
    // than 16-64 samples to stop speckling over the wide, faint skirt (agent pictures showed a grainy halo).
    float occlusion = lighting.contactMap.sample(lighting.linearClampSampler, uv, level(0)).r;
    float darkness = 1.0f - (1.0f - directional * lighting.ground.z) * (1.0f - occlusion * lighting.ground.w);
    // The G-buffer pipeline masks the other attachments (the denoiser can't smooth the ground's alpha), and never
    // traces the ground's shadows for the same reason.
    return sceneOut(float4(0.0f, 0.0f, 0.0f, darkness * fade), SurfaceData());
}

// MARK: Accumulation

/// The running average of ray-traced samples: texture 0 is this sample's resolved HDR image, texture 1 the average of
/// the samples before it. `frame.sampleIndex` is the number of samples already in the average (0: just copy).
fragment float4 accumulateFragment(BackgroundOut in [[stage_in]],
                                   texture2d<float> sample [[texture(0)]],
                                   texture2d<float> previous [[texture(1)]],
                                   constant FrameUniforms& frame [[buffer(2)]]) {
    uint2 p = uint2(in.position.xy);
    float4 s = sample.read(p);
    s = select(s, float4(0.0f), isnan(s) || isinf(s));   // one bad sample must not poison the average
    if (frame.sampleIndex == 0u) { return s; }
    return mix(previous.read(p), s, 1.0f / float(frame.sampleIndex + 1u));
}
