#include <metal_stdlib>
using namespace metal;

// The denoiser's alpha resolve and composite pass. MetalFX's temporal denoiser returns colour with alpha always 1,
// so coverage is rebuilt here: the current frame's coverage (bilinear from the input G-buffer colour alpha) is
// blended with the previous frame's resolved coverage, reprojected by the motion vectors and clamped to the local
// 3x3 input range. The result is one premultiplied HDR texture for the tone-map pass.

// Mirrors `DenoiseParamsGPU` in GPU/Denoiser.swift.
struct DenoiseParams {
    float2 inputSize;
    float2 outputSize;
    uint reset;
    float blend;                        // weight of the current frame's coverage
    uint pad0;
    uint pad1;
};
static_assert(sizeof(DenoiseParams) == 32, "DenoiseParams must match Swift's 32 bytes");

// Bilinear read with clamp-to-edge; `p` is in texel space (a texel centre is at an integer p).
static float4 bilinear(texture2d<float, access::read> t, float2 p, int2 size) {
    float2 f = floor(p);
    float2 w = p - f;
    int2 i0 = clamp(int2(f), int2(0), size - 1);
    int2 i1 = clamp(int2(f) + 1, int2(0), size - 1);
    float4 a = t.read(uint2(i0.x, i0.y));
    float4 b = t.read(uint2(i1.x, i0.y));
    float4 c = t.read(uint2(i0.x, i1.y));
    float4 d = t.read(uint2(i1.x, i1.y));
    return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
}

kernel void denoiseComposite(texture2d<float, access::read> inColor [[texture(0)]],
                             texture2d<float, access::read> inMotion [[texture(1)]],
                             texture2d<float, access::read> denoised [[texture(2)]],
                             texture2d<float, access::read> alphaPrev [[texture(3)]],
                             texture2d<float, access::write> alphaNext [[texture(4)]],
                             texture2d<float, access::write> output [[texture(5)]],
                             constant DenoiseParams& params [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uint(params.outputSize.x) || gid.y >= uint(params.outputSize.y)) { return; }
    float2 uv = (float2(gid) + 0.5f) / params.outputSize;
    float2 ip = uv * params.inputSize - 0.5f;
    int2 isize = int2(params.inputSize);
    bool reset = params.reset != 0;

    float current = bilinear(inColor, ip, isize).a;

    // Local coverage range and brightest un-premultiplied colour over the 3x3 input texels around the nearest one.
    int2 centre = int2(floor(ip + 0.5f));
    float nmin = 1.0f, nmax = 0.0f;
    float3 maxColor = float3(0.0f);
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 q = clamp(centre + int2(dx, dy), int2(0), isize - 1);
            float4 c = inColor.read(uint2(q));
            nmin = min(nmin, c.a);
            nmax = max(nmax, c.a);
            if (c.a > 0.02f) { maxColor = max(maxColor, c.rgb / c.a); }
        }
    }

    float a = current;
    if (!reset) {
        float2 m = bilinear(inMotion, ip, isize).xy;       // input pixels toward the previous position
        float2 prevUV = uv + m / params.inputSize;
        float history = current;
        if (all(prevUV >= 0.0f) && all(prevUV <= 1.0f)) {
            float2 pp = prevUV * params.outputSize - 0.5f;
            history = clamp(bilinear(alphaPrev, pp, int2(params.outputSize)).r, nmin, nmax);
        }
        a = mix(history, current, params.blend);
    }

    float3 rgb = denoised.read(gid).rgb;
    rgb = min(rgb, maxColor * a);
    rgb = max(rgb, 0.0f);
    rgb = select(float3(0.0f), rgb, isfinite(rgb));
    output.write(float4(rgb, a), gid);
    alphaNext.write(float4(a, 0.0f, 0.0f, 0.0f), gid);
}
