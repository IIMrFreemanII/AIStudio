import Foundation
import simd

/// A loaded 3D model, ready for the GPU: every mesh primitive of the default scene with its node's world transform
/// baked into the vertices, the materials (glTF metallic-roughness plus the common KHR extensions), the textures and
/// the encoded images they sample. Pure data (no Metal), so it loads off the main thread and tests without a GPU.
public struct Model3DAsset: Sendable {
    public var primitives: [MeshPrimitive]
    public var materials: [PBRMaterial]
    public var textures: [TextureRef]
    public var images: [ImageSource]
    public var name: String?

    public init(primitives: [MeshPrimitive], materials: [PBRMaterial] = [], textures: [TextureRef] = [],
                images: [ImageSource] = [], name: String? = nil) {
        self.primitives = primitives
        self.materials = materials
        self.textures = textures
        self.images = images
        self.name = name
    }

    /// The box around every primitive's positions (world space). Empty when there are no vertices.
    public var bounds: Bounds3D {
        var b = Bounds3D.empty
        for p in primitives { for v in p.positions { b.add(v) } }
        return b
    }

    /// The triangles of all primitives.
    public var faceCount: Int { primitives.reduce(0) { $0 + $1.indices.count / 3 } }
    public var vertexCount: Int { primitives.reduce(0) { $0 + $1.positions.count } }
}

/// One triangle list (glTF triangle strips and fans are converted on load), in world space.
public struct MeshPrimitive: Sendable {
    public var positions: [SIMD3<Float>]
    /// Unit normals, one per position (computed flat, as glTF asks, when the file has none).
    public var normals: [SIMD3<Float>]
    /// xyz tangent and w handedness (±1), one per position; nil when the file has none (the shader derives one).
    public var tangents: [SIMD4<Float>]?
    /// TEXCOORD_0 / TEXCOORD_1, glTF convention (v down from the image's top); nil when absent.
    public var uv0: [SIMD2<Float>]?
    public var uv1: [SIMD2<Float>]?
    /// COLOR_0 as linear RGBA; nil when absent.
    public var colors: [SIMD4<Float>]?
    /// Three per triangle, counter-clockwise front faces (glTF's winding).
    public var indices: [UInt32]
    /// Index into `Model3DAsset.materials`; nil uses the glTF default material.
    public var material: Int?
    public var name: String?

    public init(positions: [SIMD3<Float>], normals: [SIMD3<Float>], tangents: [SIMD4<Float>]? = nil,
                uv0: [SIMD2<Float>]? = nil, uv1: [SIMD2<Float>]? = nil, colors: [SIMD4<Float>]? = nil,
                indices: [UInt32], material: Int? = nil, name: String? = nil) {
        self.positions = positions
        self.normals = normals
        self.tangents = tangents
        self.uv0 = uv0
        self.uv1 = uv1
        self.colors = colors
        self.indices = indices
        self.material = material
        self.name = name
    }
}

public struct Bounds3D: Sendable, Equatable {
    public var min: SIMD3<Float>
    public var max: SIMD3<Float>

    public static let empty = Bounds3D(min: SIMD3(repeating: .infinity), max: SIMD3(repeating: -.infinity))

    public init(min: SIMD3<Float>, max: SIMD3<Float>) {
        self.min = min
        self.max = max
    }

    public var isEmpty: Bool { min.x > max.x }
    public mutating func add(_ p: SIMD3<Float>) {
        min = simd_min(min, p)
        max = simd_max(max, p)
    }

    public var center: SIMD3<Float> { isEmpty ? .zero : (min + max) / 2 }
    /// Half the box's diagonal: the bounding sphere around `center` (0 when empty).
    public var radius: Float { isEmpty ? 0 : simd_length(max - min) / 2 }
    public var size: SIMD3<Float> { isEmpty ? .zero : max - min }
}

// MARK: materials

public enum AlphaMode: String, Sendable, Codable {
    case opaque = "OPAQUE", mask = "MASK", blend = "BLEND"
}

/// glTF 2.0's material: core metallic-roughness plus KHR_materials_emissive_strength, _unlit, _clearcoat,
/// _transmission, _ior, _volume, _sheen and _specular, and KHR_texture_transform on every texture. Defaults are the
/// glTF spec's defaults (an extension that's absent leaves its fields at the "off" values).
public struct PBRMaterial: Sendable, Equatable {
    public var name: String?
    // Core.
    public var baseColorFactor = SIMD4<Float>(1, 1, 1, 1)
    public var baseColorTexture: TextureInfo?
    public var metallicFactor: Float = 1
    public var roughnessFactor: Float = 1
    /// Roughness in G, metallic in B (glTF packing).
    public var metallicRoughnessTexture: TextureInfo?
    public var normalTexture: TextureInfo?
    public var normalScale: Float = 1
    /// Occlusion in R.
    public var occlusionTexture: TextureInfo?
    public var occlusionStrength: Float = 1
    public var emissiveFactor = SIMD3<Float>(0, 0, 0)
    public var emissiveTexture: TextureInfo?
    /// KHR_materials_emissive_strength.
    public var emissiveStrength: Float = 1
    public var alphaMode: AlphaMode = .opaque
    public var alphaCutoff: Float = 0.5
    public var doubleSided = false
    /// KHR_materials_unlit.
    public var unlit = false
    // KHR_materials_clearcoat.
    public var clearcoatFactor: Float = 0
    public var clearcoatTexture: TextureInfo?
    public var clearcoatRoughnessFactor: Float = 0
    public var clearcoatRoughnessTexture: TextureInfo?
    public var clearcoatNormalTexture: TextureInfo?
    // KHR_materials_transmission, KHR_materials_ior, KHR_materials_volume.
    public var transmissionFactor: Float = 0
    public var transmissionTexture: TextureInfo?
    public var ior: Float = 1.5
    public var thicknessFactor: Float = 0
    public var thicknessTexture: TextureInfo?
    /// nil is infinite (no absorption).
    public var attenuationDistance: Float?
    public var attenuationColor = SIMD3<Float>(1, 1, 1)
    // KHR_materials_sheen.
    public var sheenColorFactor = SIMD3<Float>(0, 0, 0)
    public var sheenColorTexture: TextureInfo?
    public var sheenRoughnessFactor: Float = 0
    public var sheenRoughnessTexture: TextureInfo?
    // KHR_materials_specular.
    public var specularFactor: Float = 1
    /// Specular strength in A.
    public var specularTexture: TextureInfo?
    public var specularColorFactor = SIMD3<Float>(1, 1, 1)
    public var specularColorTexture: TextureInfo?

    public init(name: String? = nil) { self.name = name }

    /// glTF's default material (white, fully metallic and rough), for primitives without one.
    public static let gltfDefault = PBRMaterial()
}

/// A material's use of a texture: which one, which UV set, and an optional KHR_texture_transform.
public struct TextureInfo: Sendable, Equatable {
    /// Index into `Model3DAsset.textures`.
    public var texture: Int
    /// 0 = TEXCOORD_0, 1 = TEXCOORD_1 (KHR_texture_transform's texCoord override already applied).
    public var texCoord: Int
    public var transform: TextureTransform?

    public init(texture: Int, texCoord: Int = 0, transform: TextureTransform? = nil) {
        self.texture = texture
        self.texCoord = texCoord
        self.transform = transform
    }
}

/// KHR_texture_transform: uv' = T(offset) · R(rotation) · S(scale) · uv, as the extension defines it.
public struct TextureTransform: Sendable, Equatable {
    public var offset = SIMD2<Float>(0, 0)
    /// Radians, counter-clockwise in UV space.
    public var rotation: Float = 0
    public var scale = SIMD2<Float>(1, 1)

    public init(offset: SIMD2<Float> = .zero, rotation: Float = 0, scale: SIMD2<Float> = SIMD2(1, 1)) {
        self.offset = offset
        self.rotation = rotation
        self.scale = scale
    }

    /// The 3×3 matrix the extension's spec gives (column-major; multiply a column vector (u, v, 1)).
    public var matrix: simd_float3x3 {
        let t = simd_float3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(offset.x, offset.y, 1))
        let c = cos(rotation), s = sin(rotation)
        let r = simd_float3x3(SIMD3(c, -s, 0), SIMD3(s, c, 0), SIMD3(0, 0, 1))
        let sc = simd_float3x3(SIMD3(scale.x, 0, 0), SIMD3(0, scale.y, 0), SIMD3(0, 0, 1))
        return t * r * sc
    }
}

/// A glTF texture: an image and how to sample it.
public struct TextureRef: Sendable, Equatable {
    /// Index into `Model3DAsset.images`.
    public var image: Int
    public var sampler: SamplerDesc

    public init(image: Int, sampler: SamplerDesc = SamplerDesc()) {
        self.image = image
        self.sampler = sampler
    }
}

/// glTF sampler settings (the GL enum values are mapped to these on load).
public struct SamplerDesc: Sendable, Equatable, Hashable {
    public enum Filter: Sendable, Equatable, Hashable { case nearest, linear }
    public enum Wrap: Sendable, Equatable, Hashable { case repeating, clampToEdge, mirroredRepeat }

    public var magFilter: Filter = .linear
    public var minFilter: Filter = .linear
    /// Whether the minification filter uses mipmaps (glTF's *_MIPMAP_* min filters, or none given).
    public var mipmaps = true
    public var wrapS: Wrap = .repeating
    public var wrapT: Wrap = .repeating

    public init(magFilter: Filter = .linear, minFilter: Filter = .linear, mipmaps: Bool = true,
                wrapS: Wrap = .repeating, wrapT: Wrap = .repeating) {
        self.magFilter = magFilter
        self.minFilter = minFilter
        self.mipmaps = mipmaps
        self.wrapS = wrapS
        self.wrapT = wrapT
    }
}

/// An encoded image (PNG, JPEG or WebP bytes) as the file holds it; decoded when uploaded.
public struct ImageSource: Sendable, Equatable {
    public var data: Data
    public var mimeType: String?
    public var name: String?

    public init(data: Data, mimeType: String? = nil, name: String? = nil) {
        self.data = data
        self.mimeType = mimeType
        self.name = name
    }
}
