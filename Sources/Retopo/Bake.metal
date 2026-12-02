#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace metal::raytracing;

// Metal twin of SurfaceIndex.rayHits (SurfaceIndex.swift): walk up to 4 hits along each texel ray (nearest first,
// re-shot `eps` past the previous hit), count a hit when the source triangle faces the ray, keep the counted hit
// closest to the low-poly surface (smallest |t - center|).

// Swift twin: BakeRayParams in Bake.swift.
struct BakeRayParams {
    uint32_t count;
    float center;
    float tMax;
    float eps;
};
static_assert(sizeof(BakeRayParams) == 16, "BakeRayParams must match the Swift twin (16 bytes)");

kernel void bake_rays(constant BakeRayParams &p [[buffer(0)]],
                      device const packed_float3 *origins [[buffer(1)]],
                      device const packed_float3 *directions [[buffer(2)]],
                      device const packed_float3 *triNormals [[buffer(3)]],
                      device int *outTri [[buffer(4)]],
                      device float *outBary [[buffer(5)]],
                      primitive_acceleration_structure accel [[buffer(6)]],
                      uint t [[thread_position_in_grid]]) {
    if (t >= p.count) return;
    float3 o = float3(origins[t]);
    float3 d = float3(directions[t]);
    intersector<triangle_data> isect;
    isect.assume_geometry_type(geometry_type::triangle);
    isect.accept_any_intersection(false);
    float tmin = 0;
    float bestScore = INFINITY;
    int bestTri = -1;
    float2 bestBary = float2(0);
    for (int k = 0; k < 4; k++) {
        ray r(o, d, tmin, p.tMax);
        auto hit = isect.intersect(r, accel);
        if (hit.type == intersection_type::none) break;
        float dist = hit.distance;
        uint id = hit.primitive_id;
        if (dot(float3(triNormals[id]), d) < 0) {
            float score = abs(dist - p.center);
            if (score < bestScore) {
                bestScore = score;
                bestTri = int(id);
                bestBary = hit.triangle_barycentric_coord;
            }
        }
        tmin = dist + p.eps;
        if (tmin >= p.tMax) break;
    }
    outTri[t] = bestTri;
    outBary[t * 2] = bestBary.x;
    outBary[t * 2 + 1] = bestBary.y;
}
