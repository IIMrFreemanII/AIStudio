#include <metal_stdlib>
using namespace metal;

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
    uint pad;
    float4 sh[9];                       // 224
};
static_assert(sizeof(FrameUniforms) == 368, "FrameUniforms must match Swift's 368 bytes");
static_assert(__builtin_offsetof(FrameUniforms, specularCube) == 192, "FrameUniforms.specularCube offset");
static_assert(__builtin_offsetof(FrameUniforms, sh) == 224, "FrameUniforms.sh offset");

struct DrawGPU {
    uint material;
    uint flags;
};
static_assert(sizeof(DrawGPU) == 8, "DrawGPU must match Swift's 8 bytes");

/// One marker (a pin) of the instance table: the centre already lifted off the surface, the radius, linear colour.
struct MarkerGPU {
    packed_float3 center;   // 0
    float radius;           // 12
    float4 color;           // 16
};
static_assert(sizeof(MarkerGPU) == 32, "MarkerGPU must match Swift's 32 bytes");
static_assert(__builtin_offsetof(MarkerGPU, color) == 16, "MarkerGPU.color offset");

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

fragment float4 backgroundFragment(BackgroundOut in [[stage_in]], constant FrameUniforms& frame [[buffer(2)]]) {
    if (frame.backgroundMode == 1u) { return frame.backgroundColor; }
    if (frame.backgroundMode == 2u) { return float4(0.0f); }
    // The camera ray through this pixel (reversed Z: depth 1 is the near plane, 0 the far plane).
    float4 world = frame.inverseViewProjection * float4(in.ndc, 0.5f, 1.0f);
    float3 dir = normalize(world.xyz / world.w - frame.cameraPosition.xyz);
    float mip = clamp(frame.backgroundBlur, 0.0f, 1.0f) * (frame.specularMipCount - 1.0f);
    return float4(environmentRadiance(frame, dir, mip), 1.0f);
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

fragment float4 pbrFragment(VertexOut in [[stage_in]],
                            float3 bary [[barycentric_coord]],
                            bool frontFacing [[front_facing]],
                            constant FrameUniforms& frame [[buffer(2)]],
                            const device MaterialGPU* materials [[buffer(3)]],
                            const device DrawGPU* draws [[buffer(4)]],
                            const device TextureTransformGPU* transforms [[buffer(5)]]) {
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
    if ((m.flags & kUnlit) && mode == kModeLit) { return float4(base.rgb * alpha, alpha); }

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

    // Debug views output their value on its own; the tone-map pass leaves them untouched. Colours are linear (the
    // sRGB target encodes them as the artist saw them); data (normals, scalars, checker) is written so the 8-bit
    // pixel equals value * 255.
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
    // Specular occlusion from the occlusion texture (Lagarde).
    float specularOcclusion = saturate(pow(NoV + ao, exp2(-16.0f * rough - 1.0f)) - 1.0f + ao);
    float3 specular = environmentRadiance(frame, R, rough * lastMip) * specularEnergy * specularOcclusion;

    // Diffuse: SH irradiance, with the share left after specular. Transmission replaces its share of the dielectric
    // diffuse by the environment seen along the refracted ray (thin walled when thickness is 0), tinted by the base
    // colour and absorbed by the volume (Beer-Lambert).
    float3 diffuse = baseColor * irradianceSH(frame, n) * ao;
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

    // Sheen: Charlie IBL approximation (the cube at the sheen roughness, scaled by the LUT's directional albedo),
    // darkening what is below by the albedo the sheen takes.
    if (sheen) {
        float3 sheenColor = m.sheen.rgb;
        if (hasSlot(m, kSlotSheenColor)) {
            sheenColor *= sampleSlot(m, kSlotSheenColor, slotUV(m, kSlotSheenColor, in.uv, transforms)).rgb;
        }
        float sheenRoughness = m.sheen.w;
        if (hasSlot(m, kSlotSheenRoughness)) {
            sheenRoughness *= sampleSlot(m, kSlotSheenRoughness, slotUV(m, kSlotSheenRoughness, in.uv, transforms)).a;
        }
        sheenRoughness = clamp(sheenRoughness, kMinRoughness, 1.0f);
        float albedo = frame.brdfLUT.sample(frame.environmentSampler, float2(NoV, sheenRoughness)).b;
        color = color * (1.0f - maxComponent3(sheenColor) * albedo)
            + environmentRadiance(frame, R, sheenRoughness * lastMip) * sheenColor * albedo;
    }

    // Clearcoat: a second GGX lobe (F0 0.04) on the coat normal over everything below.
    if (coat) {
        float coatFactor = m.clearcoat;
        if (hasSlot(m, kSlotClearcoat)) {
            coatFactor *= sampleSlot(m, kSlotClearcoat, slotUV(m, kSlotClearcoat, in.uv, transforms)).r;
        }
        float coatRoughness = m.clearcoatRoughness;
        if (hasSlot(m, kSlotClearcoatRoughness)) {
            coatRoughness *= sampleSlot(m, kSlotClearcoatRoughness, slotUV(m, kSlotClearcoatRoughness, in.uv, transforms)).g;
        }
        coatRoughness = clamp(coatRoughness, kMinRoughness, 1.0f);
        float3 nc = ng;
        if (hasSlot(m, kSlotClearcoatNormal)) {
            float2 uv = slotUV(m, kSlotClearcoatNormal, in.uv, transforms);
            float3 ts = sampleSlot(m, kSlotClearcoatNormal, uv).xyz * 2.0f - 1.0f;
            float3x3 tbn = tangentFrame(ngRaw, in.tangent, in.worldPosition, uv);
            nc = normalize((tbn[0] * ts.x + tbn[1] * ts.y + tbn[2] * ts.z) * flip);
        }
        float NoVc = clamp(dot(nc, V), 1e-4f, 1.0f);
        float2 abc = frame.brdfLUT.sample(frame.environmentSampler, float2(NoVc, coatRoughness)).rg;
        float fresnelCoat = 0.04f + 0.96f * pow(1.0f - NoVc, 5.0f);
        float3 coatSpecular = environmentRadiance(frame, reflect(-V, nc), coatRoughness * lastMip)
            * (0.04f * abc.x + abc.y);
        color = color * (1.0f - coatFactor * fresnelCoat) + coatSpecular * coatFactor;
    }

    // Wireframe: clay with the triangle edges, about one pixel wide.
    if (mode == kModeWireframe) {
        float3 w = smoothstep(float3(0.0f), fwidth(bary), bary);
        float edge = 1.0f - min(w.x, min(w.y, w.z));
        color = mix(color, float3(0.05f), edge * 0.9f);
    }
    return float4(color * alpha, alpha);
}

// MARK: Markers

struct MarkerOut {
    float4 position [[position]];
    float3 color;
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
    return out;
}

/// Unlit: the marker's HDR colour as is (before exposure and tone mapping; not scaled by the environment).
fragment float4 markerFragment(MarkerOut in [[stage_in]]) {
    return float4(in.color, 1.0f);
}
