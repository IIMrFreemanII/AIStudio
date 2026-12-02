#include <metal_stdlib>
using namespace metal;

// Post effects on the linear HDR image: depth of field, bloom, vignette. See GPU/PostEffects.swift.

// Mirrors `PostParamsGPU` in GPU/PostEffects.swift.
struct PostParams {
    float2 size;                // output width, height in pixels
    float2 depthToDistance;     // view distance = y / (d + x) for reversed-Z depth d
    float focusDistance;
    float cocScale;             // pixels: aperture x maxBlur x height
    float maxCoC;               // pixels: the cap, also the gather radius
    float bloomIntensity;
    float bloomRadius;          // tent radius in source texels
    float bloomLevels;
    float vignetteIntensity;
    float vignetteSmoothness;
    uint flags;                 // 1 depth of field, 2 bloom, 4 vignette
    float focusRange;           // share of focusDistance in front and behind that stays sharp
    uint pad1;
    uint pad2;
};
static_assert(sizeof(PostParams) == 64, "PostParams must match PostParamsGPU's 64 bytes");

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge, coord::normalized);
constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge, coord::normalized);

static float viewDistance(constant PostParams &p, float d) {
    return p.depthToDistance.y / (d + p.depthToDistance.x);
}

static float cocOf(constant PostParams &p, float dist) {
    // Sharp within ±focusRange × focus; beyond that the blur grows like a lens's (distance from the band over the
    // distance), reaching cocScale at infinity.
    float outside = max(abs(dist - p.focusDistance) - p.focusRange * p.focusDistance, 0.0f);
    return min(p.cocScale * outside / max(dist, 1e-6f), p.maxCoC);
}

kernel void postDepthOfField(texture2d<float, access::sample> input [[texture(0)]],
                             depth2d<float, access::sample> depth [[texture(1)]],
                             texture2d<float, access::write> output [[texture(2)]],
                             constant PostParams &params [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / params.size;
    float4 centre = input.sample(linearClamp, uv);
    if (params.maxCoC < 0.5) { output.write(centre, gid); return; }
    float dc = viewDistance(params, depth.sample(nearestClamp, uv));
    float c0 = cocOf(params, dc);
    float4 sum = centre;
    float wsum = 1.0;
    const int taps = 48;
    for (int k = 0; k < taps; k++) {
        float r = params.maxCoC * sqrt((float(k) + 0.5) / float(taps));
        float theta = float(k) * 2.39996323;
        float2 tapUV = uv + r * float2(cos(theta), sin(theta)) / params.size;
        float4 col = input.sample(linearClamp, tapUV);
        float dt = viewDistance(params, depth.sample(nearestClamp, tapUV));
        float ct = cocOf(params, dt);
        float effective = dt > dc ? min(ct, c0) : ct;
        float w = saturate(effective - r + 1.0);
        sum += w * col;
        wsum += w;
    }
    output.write(sum / wsum, gid);
}

static float3 finite3(float3 v) {
    return select(float3(0.0), max(v, 0.0), isfinite(v));
}

static float lumaOf(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

struct Taps13 { float3 a, b, c, d, e, f, g, h, i, j, k, l, m; };

static Taps13 gather13(texture2d<float, access::sample> src, float2 uv) {
    float2 t = 1.0 / float2(src.get_width(), src.get_height());
    auto s = [&](float2 o) { return src.sample(linearClamp, uv + o * t).rgb; };
    Taps13 r;
    r.a = s(float2(-2, 2));  r.b = s(float2(0, 2));  r.c = s(float2(2, 2));
    r.d = s(float2(-2, 0));  r.e = s(float2(0, 0));  r.f = s(float2(2, 0));
    r.g = s(float2(-2, -2)); r.h = s(float2(0, -2)); r.i = s(float2(2, -2));
    r.j = s(float2(-1, 1));  r.k = s(float2(1, 1));
    r.l = s(float2(-1, -1)); r.m = s(float2(1, -1));
    return r;
}

kernel void postBloomDownFirst(texture2d<float, access::sample> src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               constant PostParams &params [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    Taps13 t = gather13(src, uv);
    float3 g0 = (t.j + t.k + t.l + t.m) * 0.25;
    float3 g1 = (t.a + t.b + t.d + t.e) * 0.25;
    float3 g2 = (t.b + t.c + t.e + t.f) * 0.25;
    float3 g3 = (t.d + t.e + t.g + t.h) * 0.25;
    float3 g4 = (t.e + t.f + t.h + t.i) * 0.25;
    float w0 = 0.5 / (1.0 + lumaOf(g0));
    float w1 = 0.125 / (1.0 + lumaOf(g1));
    float w2 = 0.125 / (1.0 + lumaOf(g2));
    float w3 = 0.125 / (1.0 + lumaOf(g3));
    float w4 = 0.125 / (1.0 + lumaOf(g4));
    float3 rgb = (w0 * g0 + w1 * g1 + w2 * g2 + w3 * g3 + w4 * g4) / (w0 + w1 + w2 + w3 + w4);
    dst.write(float4(finite3(rgb), 0.0), gid);
}

kernel void postBloomDown(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          constant PostParams &params [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    Taps13 t = gather13(src, uv);
    float3 rgb = t.e * 0.125 + (t.a + t.c + t.g + t.i) * 0.03125 + (t.b + t.d + t.f + t.h) * 0.0625
               + (t.j + t.k + t.l + t.m) * 0.125;
    dst.write(float4(finite3(rgb), 0.0), gid);
}

kernel void postBloomUp(texture2d<float, access::sample> src [[texture(0)]],
                        texture2d<float, access::read> base [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant PostParams &params [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 t = params.bloomRadius / float2(src.get_width(), src.get_height());
    float3 sum = float3(0.0);
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float w = float((2 - abs(x)) * (2 - abs(y)));
            sum += w * src.sample(linearClamp, uv + float2(x, y) * t).rgb;
        }
    }
    float3 rgb = base.read(gid).rgb + sum / 16.0;
    dst.write(float4(finite3(rgb), 0.0), gid);
}

kernel void postComposite(texture2d<float, access::read> source [[texture(0)]],
                          texture2d<float, access::sample> bloom [[texture(1)]],
                          texture2d<float, access::write> output [[texture(2)]],
                          constant PostParams &params [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / params.size;
    float4 c = source.read(gid);
    float3 rgb = c.rgb;
    float a = c.a;
    if (params.flags & 2u) {
        float3 b = bloom.sample(linearClamp, uv).rgb / params.bloomLevels;
        rgb = mix(c.rgb, b, params.bloomIntensity);
        a = max(c.a, min(1.0, max(rgb.r, max(rgb.g, rgb.b))));
    }
    if (params.flags & 4u) {
        float dd = length((uv - 0.5) * 2.0) / sqrt(2.0);
        rgb *= 1.0 - params.vignetteIntensity * smoothstep(1.0 - params.vignetteSmoothness, 1.0001, dd);
    }
    output.write(float4(finite3(rgb), a), gid);
}
