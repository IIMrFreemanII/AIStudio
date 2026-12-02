#include <metal_stdlib>
using namespace metal;

// Puts MetalFX's two in-between frames together: the colour interpolator's premultiplied HDR (its alpha is always 1)
// and the coverage interpolator's alpha. Both warp by the same depth and motion, so they stay consistent; the colour
// is kept finite, non-negative and zero where nothing is covered.
kernel void interpolationComposite(texture2d<float, access::read> color [[texture(0)]],
                                   texture2d<float, access::read> alpha [[texture(1)]],
                                   texture2d<float, access::write> output [[texture(2)]],
                                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
    float a = saturate(alpha.read(gid).r);
    float3 rgb = max(color.read(gid).rgb, 0.0f);
    rgb = select(float3(0.0f), rgb, isfinite(rgb));
    if (!(a > 1.0f / 512.0f)) { a = 0.0f; rgb = float3(0.0f); }
    output.write(float4(rgb, a), gid);
}
