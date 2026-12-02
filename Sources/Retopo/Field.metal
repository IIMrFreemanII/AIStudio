#include <metal_stdlib>
using namespace metal;

// Metal twin of OrientationField.solveCPU (Smoother.run and the prolongation) and of RoSy in FieldHierarchy.swift.
// Same operation order as the Swift code so the results match to float rounding.
#pragma METAL fp math_mode(safe)

// Swift twin: FieldSmoothParams in FieldGPU.swift. `startShift` = level index: adjStart holds count+1 entries per level,
// so the global vertex i reads adjStart[i + startShift].
struct FieldSmoothParams {
    uint32_t first;
    uint32_t count;
    float lambda;
    uint32_t startShift;
};
static_assert(sizeof(FieldSmoothParams) == 16, "FieldSmoothParams must match the Swift twin (16 bytes)");

// Swift twin: FieldProlongParams in FieldGPU.swift.
struct FieldProlongParams {
    uint32_t fineOffset;
    uint32_t fineCount;
    uint32_t pad0;
    uint32_t pad1;
};
static_assert(sizeof(FieldProlongParams) == 16, "FieldProlongParams must match the Swift twin (16 bytes)");

static inline float3 load3(device const float *a, uint i) {
    return float3(a[i * 3], a[i * 3 + 1], a[i * 3 + 2]);
}

static inline void compat4(float3 q0, float3 n0, float3 q1, float3 n1, thread float3 &outA, thread float3 &outB) {
    float3 a1 = cross(n0, q0), b1 = cross(n1, q1);
    float best = abs(dot(q0, q1));
    float3 a = q0, b = q1;
    float d = dot(q0, q1);
    float d01 = dot(q0, b1);
    if (abs(d01) > best) { best = abs(d01); a = q0; b = b1; d = d01; }
    float d10 = dot(a1, q1);
    if (abs(d10) > best) { best = abs(d10); a = a1; b = q1; d = d10; }
    float d11 = dot(a1, b1);
    if (abs(d11) > best) { a = a1; b = b1; d = d11; }
    outA = a;
    outB = d < 0 ? -b : b;
}

static inline float3 fallbackTangent(float3 n) {
    float ax = abs(n.x), ay = abs(n.y), az = abs(n.z);
    float3 axis = float3(1, 0, 0);
    if (ay < ax && ay <= az) axis = float3(0, 1, 0);
    if (az < ax && az < ay) axis = float3(0, 0, 1);
    float3 c = cross(n, axis);
    float l = length(c);
    return l > 1e-20f ? c / l : float3(1, 0, 0);
}

// v projected onto the tangent plane of n, normalised; false when shorter than 1e-6 before normalising.
static inline bool tangent(float3 v, float3 n, thread float3 &out) {
    float3 t = v - n * dot(n, v);
    float l = length(t);
    if (l < 1e-6f) return false;
    out = t / l;
    return true;
}

kernel void field_smooth(constant FieldSmoothParams &p [[buffer(0)]],
                         device float *q [[buffer(1)]],
                         device const float *nrm [[buffer(2)]],
                         device const int *adjStart [[buffer(3)]],
                         device const int *adj [[buffer(4)]],
                         device const float *weight [[buffer(5)]],
                         device const float *constraint [[buffer(6)]],
                         device const int *order [[buffer(7)]],
                         device const float *guide [[buffer(8)]],
                         device const float *guideWeight [[buffer(9)]],
                         uint t [[thread_position_in_grid]]) {
    if (t >= p.count) return;
    uint i = uint(order[p.first + t]);
    if (constraint[i * 3] != 0 || constraint[i * 3 + 1] != 0 || constraint[i * 3 + 2] != 0) return;
    float3 cur = load3(q, i);
    float3 ni = load3(nrm, i);
    float wsum = 0;
    int lo = adjStart[i + p.startShift], hi = adjStart[i + p.startShift + 1];
    for (int k = lo; k < hi; k++) {
        uint j = uint(adj[k]);
        float w = weight[k];
        float3 a, b;
        compat4(cur, ni, load3(q, j), load3(nrm, j), a, b);
        float3 tt = a * wsum + b * w;
        wsum += w;
        tt -= ni * dot(ni, tt);
        float l = length(tt);
        if (l >= 1e-20f) cur = tt / l;
    }
    float gw = guideWeight[i];
    if (p.lambda > 0 && gw > 0) {
        float3 a, b;
        compat4(cur, ni, load3(guide, i), ni, a, b);
        float3 tt = a * wsum + b * (p.lambda * gw * wsum);
        tt -= ni * dot(ni, tt);
        float l = length(tt);
        if (l >= 1e-20f) cur = tt / l;
    }
    q[i * 3] = cur.x; q[i * 3 + 1] = cur.y; q[i * 3 + 2] = cur.z;
}

kernel void field_prolong(constant FieldProlongParams &p [[buffer(0)]],
                          device float *q [[buffer(1)]],
                          device const float *nrm [[buffer(2)]],
                          device const int *toCoarse [[buffer(3)]],
                          device const float *constraint [[buffer(4)]],
                          uint t [[thread_position_in_grid]]) {
    if (t >= p.fineCount) return;
    uint v = p.fineOffset + t;
    uint c = uint(toCoarse[v]);
    float3 n = load3(nrm, v);
    float3 u;
    if (!tangent(load3(q, c), n, u)) u = fallbackTangent(n);
    q[v * 3] = u.x; q[v * 3 + 1] = u.y; q[v * 3 + 2] = u.z;
    if (constraint[v * 3] != 0 || constraint[v * 3 + 1] != 0 || constraint[v * 3 + 2] != 0) {
        q[v * 3] = constraint[v * 3]; q[v * 3 + 1] = constraint[v * 3 + 1]; q[v * 3 + 2] = constraint[v * 3 + 2];
    }
}
