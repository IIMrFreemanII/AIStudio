#include <metal_stdlib>
using namespace metal;

// Image-based lighting bakes: equirect -> cube, GGX prefilter, split-sum LUT. The structs mirror the Swift ones in
// Environment/EnvironmentMap.swift (BakeParams) and Environment/BRDFTables.swift (BRDFParams).
//
// Direction convention (right-handed, y up): equirect u = 0.5 + atan2(d.x, -d.z) / 2pi, v = acos(d.y) / pi (v = 0 is +Y,
// the top row), so the image centre looks down -Z. The cube uses Metal's standard face orientation.

struct BakeParams {
    uint faceSize;                  // pixels per face of the mip being written
    uint sampleCount;               // GGX samples (prefilter)
    float roughness;                // perceptual roughness of this mip
    float sourceMaxLevel;           // last mip of the equirect source
    float sourceTexelSolidAngle;    // 4pi / (width * height) of the source's level 0
    uint pad0;
    uint pad1;
    uint pad2;
};
static_assert(sizeof(BakeParams) == 32, "BakeParams must match Swift's 32 bytes");

struct BRDFParams {
    uint size;                      // LUT is size x size
    uint sampleCount;
    uint pad0;
    uint pad1;
};
static_assert(sizeof(BRDFParams) == 16, "BRDFParams must match Swift's 16 bytes");

constant float kPi = 3.14159265358979f;
constant float kHalfMax = 65504.0f;

constexpr sampler equirectSampler(coord::normalized, filter::linear, mip_filter::linear,
                                  s_address::repeat, t_address::clamp_to_edge);

static float2 equirectUV(float3 d) {
    return float2(0.5f + atan2(d.x, -d.z) / (2.0f * kPi), acos(clamp(d.y, -1.0f, 1.0f)) / kPi);
}

/// World direction of a cube texel: `uv` in [-1, 1], t pointing down the face's image (Metal's face orientation).
static float3 cubeDirection(uint face, float2 uv) {
    float s = uv.x, t = uv.y;
    switch (face) {
        case 0: return float3(1.0f, -t, -s);    // +X
        case 1: return float3(-1.0f, -t, s);    // -X
        case 2: return float3(s, 1.0f, t);      // +Y
        case 3: return float3(s, -1.0f, -t);    // -Y
        case 4: return float3(s, -t, 1.0f);     // +Z
        default: return float3(-s, -t, -1.0f);  // -Z
    }
}

static float2 hammersley(uint i, uint n) {
    return float2((float(i) + 0.5f) / float(n), float(reverse_bits(i)) * 2.3283064365386963e-10f);
}

static half4 toHalf(float3 c) {
    return half4(half3(min(c, kHalfMax)), half(1));
}

/// Mip 0 of the cube: the equirect sampled bilinearly. Grid: faceSize x faceSize x 6.
kernel void equirectToCube(texture2d<float> source [[texture(0)]],
                           texture2d_array<half, access::write> dest [[texture(1)]],
                           constant BakeParams &p [[buffer(0)]],
                           uint3 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.faceSize || gid.y >= p.faceSize || gid.z >= 6) return;
    float2 uv = (float2(gid.xy) + 0.5f) / float(p.faceSize) * 2.0f - 1.0f;
    float3 d = normalize(cubeDirection(gid.z, uv));
    float3 c = source.sample(equirectSampler, equirectUV(d), level(0)).rgb;
    dest.write(toHalf(c), gid.xy, gid.z);
}

/// One roughness level of the cube (mips 1...): GGX importance sampling with N = V = R, filtered by reading the source
/// at the mip whose texel solid angle matches the sample's (Karis 2013, GPU Gems 3 ch. 20). Grid: faceSize^2 x 6.
kernel void prefilterSpecular(texture2d<float> source [[texture(0)]],
                              texture2d_array<half, access::write> dest [[texture(1)]],
                              constant BakeParams &p [[buffer(0)]],
                              uint3 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.faceSize || gid.y >= p.faceSize || gid.z >= 6) return;
    float2 uv = (float2(gid.xy) + 0.5f) / float(p.faceSize) * 2.0f - 1.0f;
    float3 n = normalize(cubeDirection(gid.z, uv));
    float3 up = abs(n.z) < 0.999f ? float3(0, 0, 1) : float3(1, 0, 0);
    float3 tx = normalize(cross(up, n));
    float3 ty = cross(n, tx);

    float a = max(p.roughness * p.roughness, 1e-3f);
    float a2 = a * a;
    float3 sum = 0.0f;
    float weight = 0.0f;
    for (uint i = 0; i < p.sampleCount; i++) {
        float2 xi = hammersley(i, p.sampleCount);
        float cosT = sqrt((1.0f - xi.y) / (1.0f + (a2 - 1.0f) * xi.y));
        float sinT = sqrt(max(1.0f - cosT * cosT, 0.0f));
        float phi = 2.0f * kPi * xi.x;
        float3 h = tx * (sinT * cos(phi)) + ty * (sinT * sin(phi)) + n * cosT;
        float3 l = 2.0f * cosT * h - n;
        float nol = dot(n, l);
        if (nol <= 0.0f) continue;
        // pdf(L) = D * NoH / (4 VoH) = D / 4 when V = N.
        float denom = cosT * cosT * (a2 - 1.0f) + 1.0f;
        float D = a2 / (kPi * denom * denom);
        float pdf = D * 0.25f;
        float sampleSolidAngle = 1.0f / (float(p.sampleCount) * pdf + 1e-6f);
        float lod = clamp(0.5f * log2(sampleSolidAngle / p.sourceTexelSolidAngle) + 1.0f, 0.0f, p.sourceMaxLevel);
        sum += source.sample(equirectSampler, equirectUV(l), level(lod)).rgb * nol;
        weight += nol;
    }
    dest.write(toHalf(sum / max(weight, 1e-6f)), gid.xy, gid.z);
}

static float visibilitySmithGGXCorrelated(float nov, float nol, float a) {
    float a2 = a * a;
    float gv = nol * sqrt((nov - a2 * nov) * nov + a2);
    float gl = nov * sqrt((nol - a2 * nol) * nol + a2);
    return 0.5f / max(gv + gl, 1e-6f);
}

/// Neubelt & Pettineo's sheen visibility.
static float visibilityNeubelt(float nov, float nol) {
    return 1.0f / (4.0f * (nol + nov - nol * nov));
}

/// The split-sum table: x = N.V, y = perceptual roughness (texel centres), r = A, g = B, b = Charlie sheen albedo.
kernel void integrateBRDF(texture2d<half, access::write> lut [[texture(0)]],
                          constant BRDFParams &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.size || gid.y >= p.size) return;
    float nov = (float(gid.x) + 0.5f) / float(p.size);
    float roughness = (float(gid.y) + 0.5f) / float(p.size);
    float a = max(roughness * roughness, 1e-4f);
    float a2 = a * a;
    float3 v = float3(sqrt(1.0f - nov * nov), 0.0f, nov);

    float A = 0.0f, B = 0.0f, E = 0.0f;
    for (uint i = 0; i < p.sampleCount; i++) {
        float2 xi = hammersley(i, p.sampleCount);
        float phi = 2.0f * kPi * xi.x;

        // GGX half vector.
        float cosT = sqrt((1.0f - xi.y) / (1.0f + (a2 - 1.0f) * xi.y));
        float sinT = sqrt(max(1.0f - cosT * cosT, 0.0f));
        float3 h = float3(sinT * cos(phi), sinT * sin(phi), cosT);
        float voh = dot(v, h);
        float3 l = 2.0f * voh * h - v;
        float nol = l.z;
        if (nol > 0.0f && voh > 0.0f) {
            float vis = visibilitySmithGGXCorrelated(nov, nol, a) * nol * voh / cosT;
            float fc = pow(1.0f - voh, 5.0f);
            A += vis * (1.0f - fc);
            B += vis * fc;
        }

        // Charlie half vector: sin(theta) = u^(a / (2a + 1)).
        float sinC = pow(xi.y, a / (2.0f * a + 1.0f));
        float cosC = sqrt(max(1.0f - sinC * sinC, 0.0f));
        float3 hc = float3(sinC * cos(phi), sinC * sin(phi), cosC);
        float vohc = dot(v, hc);
        float3 lc = 2.0f * vohc * hc - v;
        if (lc.z > 0.0f && vohc > 0.0f && cosC > 1e-4f) {
            E += visibilityNeubelt(nov, lc.z) * lc.z * vohc / cosC;
        }
    }
    float scale = 4.0f / float(p.sampleCount);
    float3 r = clamp(float3(A, B, E) * scale, 0.0f, 1.0f);
    lut.write(half4(half3(r), half(1)), gid);
}
