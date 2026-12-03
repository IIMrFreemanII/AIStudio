import Foundation
import simd

/// A loaded 3D model, ready for the GPU, laid out data-oriented (.claude/skills/data-oriented):
/// - `mesh`: flat per-vertex streams shared by every primitive, split by who reads them (positions alone for depth,
///   shadows, ray tracing and picking; shading attributes apart), with absolute indices;
/// - `primitives`: one range per glTF primitive into those streams, plus its material id;
/// - `materials`, `textures`, `images`: tables the ranges and materials index into.
/// Every primitive of the default scene has its node's world transform baked in. Pure data (no Metal), so it loads
/// off the main thread and tests without a GPU.
public struct Model3DAsset: Sendable {
    public var mesh = MeshStreams()
    public var primitives: [PrimitiveRange] = []
    /// Cold: one per primitive, for messages and debugging.
    public var primitiveNames: [String?] = []
    public var materials: [PBRMaterial]
    public var textures: [TextureRef]
    public var images: [ImageSource]
    public var name: String?
    /// The box around every position, kept up to date by `appendPrimitive`.
    public private(set) var bounds = Bounds3D.empty

    public init(materials: [PBRMaterial] = [], textures: [TextureRef] = [], images: [ImageSource] = [],
                name: String? = nil) {
        self.materials = materials
        self.textures = textures
        self.images = images
        self.name = name
    }

    public var faceCount: Int { mesh.indices.count / 3 }
    public var vertexCount: Int { mesh.positions.count }

    /// Appends one triangle list as a new range. `indices` are local (0..<positions.count) and become absolute;
    /// absent streams are filled with their defaults (normal +Z, tangent w = 0 meaning "none", uv 0, colour white) so
    /// every stream stays as long as `positions`. The loader and tests build models with this.
    public mutating func appendPrimitive(positions: [SIMD3<Float>], normals: [SIMD3<Float>]? = nil,
                                         tangents: [SIMD4<Float>]? = nil, uv0: [SIMD2<Float>]? = nil,
                                         uv1: [SIMD2<Float>]? = nil, colors: [SIMD4<Float>]? = nil,
                                         indices: [UInt32], material: Int? = nil, name: String? = nil,
                                         quadPairs: Bool = false) {
        let n = positions.count
        // typed array: the untyped literal of five optional counts cost ~1.2 s of type checking
        let counts: [Int?] = [normals?.count, tangents?.count, uv0?.count, uv1?.count, colors?.count]
        precondition(counts.allSatisfy { $0 == nil || $0 == n }, "every stream given to appendPrimitive has one value per position")
        let firstVertex = UInt32(mesh.positions.count)
        let firstIndex = UInt32(mesh.indices.count)
        var attributes: AttributeMask = []
        mesh.reserveCapacity(vertices: mesh.positions.count + n, indices: mesh.indices.count + indices.count)
        for p in positions {
            mesh.positions.append(Float3(p))
            bounds.add(p)
        }
        if let normals { attributes.insert(.normals); for v in normals { mesh.normals.append(Float3(v)) } }
        else { mesh.normals.append(contentsOf: repeatElement(Float3(0, 0, 1), count: n)) }
        if let tangents { attributes.insert(.tangents); mesh.tangents.append(contentsOf: tangents) }
        else { mesh.tangents.append(contentsOf: repeatElement(.zero, count: n)) }
        if let uv0 { attributes.insert(.uv0); mesh.uv0.append(contentsOf: uv0) }
        else { mesh.uv0.append(contentsOf: repeatElement(.zero, count: n)) }
        if let uv1 { attributes.insert(.uv1); mesh.uv1.append(contentsOf: uv1) }
        else { mesh.uv1.append(contentsOf: repeatElement(.zero, count: n)) }
        if let colors { attributes.insert(.colors); mesh.colors.append(contentsOf: colors) }
        else { mesh.colors.append(contentsOf: repeatElement(SIMD4(1, 1, 1, 1), count: n)) }
        let quads = quadPairs && Self.rotateQuadPairs(indices, positions: positions) { mesh.indices.append(firstVertex + $0) }
        if !quads { for i in indices { mesh.indices.append(firstVertex + i) } }
        primitives.append(PrimitiveRange(firstIndex: firstIndex, indexCount: UInt32(indices.count),
                                         firstVertex: firstVertex, vertexCount: UInt32(n),
                                         material: material.map(Int32.init) ?? -1, attributes: attributes,
                                         quadPairs: quads))
        primitiveNames.append(name)
    }

    /// One primitive's data copied out with local indices: for tests and debugging, not for hot paths. Streams the
    /// file didn't have come back nil (normals too, when they were never given).
    public func primitiveCopy(_ i: Int) -> PrimitiveCopy {
        let r = primitives[i]
        let v = Int(r.firstVertex)..<Int(r.firstVertex + r.vertexCount)
        let a = r.attributes
        return PrimitiveCopy(
            positions: mesh.positions[v].map(\.simd),
            normals: a.contains(.normals) ? mesh.normals[v].map(\.simd) : nil,
            tangents: a.contains(.tangents) ? Array(mesh.tangents[v]) : nil,
            uv0: a.contains(.uv0) ? Array(mesh.uv0[v]) : nil,
            uv1: a.contains(.uv1) ? Array(mesh.uv1[v]) : nil,
            colors: a.contains(.colors) ? Array(mesh.colors[v]) : nil,
            indices: mesh.indices[Int(r.firstIndex)..<Int(r.firstIndex + r.indexCount)].map { $0 - r.firstVertex },
            material: r.material < 0 ? nil : Int(r.material),
            name: primitiveNames[i])
    }
}

/// Three packed floats (12 bytes, unlike `SIMD3<Float>`'s 16): the element of the tightly packed position and normal
/// streams, uploaded to the GPU as is (`packed_float3` in MSL).
public struct Float3: Sendable, Equatable, Hashable {
    public var x: Float, y: Float, z: Float
    public init(_ x: Float, _ y: Float, _ z: Float) { self.x = x; self.y = y; self.z = z }
    public init(_ v: SIMD3<Float>) { x = v.x; y = v.y; z = v.z }
    public var simd: SIMD3<Float> { SIMD3(x, y, z) }
}

/// Per-vertex streams of a whole model, all the same length (one value per vertex), in world space.
public struct MeshStreams: Sendable, Equatable {
    /// Hot: read by every pass (depth, shading, shadows, ray tracing, picking).
    public var positions: [Float3] = []
    /// Unit normals (computed flat, as glTF asks, when the file has none).
    public var normals: [Float3] = []
    /// xyz tangent and w handedness (±1); w = 0 where the file had none (the shader derives one).
    public var tangents: [SIMD4<Float>] = []
    /// TEXCOORD_0 / TEXCOORD_1, glTF convention (v down from the image's top); 0 where absent.
    public var uv0: [SIMD2<Float>] = []
    public var uv1: [SIMD2<Float>] = []
    /// COLOR_0 as linear RGBA; white where absent.
    public var colors: [SIMD4<Float>] = []
    /// Absolute vertex indices, three per triangle, counter-clockwise front faces (glTF's winding).
    public var indices: [UInt32] = []

    public init() {}

    public mutating func reserveCapacity(vertices: Int, indices count: Int) {
        positions.reserveCapacity(vertices)
        normals.reserveCapacity(vertices)
        tangents.reserveCapacity(vertices)
        uv0.reserveCapacity(vertices)
        uv1.reserveCapacity(vertices)
        colors.reserveCapacity(vertices)
        indices.reserveCapacity(count)
    }
}

/// Which streams a primitive really had in the file (the others hold defaults).
public struct AttributeMask: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let normals = AttributeMask(rawValue: 1 << 0)
    public static let tangents = AttributeMask(rawValue: 1 << 1)
    public static let uv0 = AttributeMask(rawValue: 1 << 2)
    public static let uv1 = AttributeMask(rawValue: 1 << 3)
    public static let colors = AttributeMask(rawValue: 1 << 4)
}

/// One primitive: a triangle list as ranges into `MeshStreams` and a material id.
public struct PrimitiveRange: Sendable, Equatable {
    public var firstIndex: UInt32
    public var indexCount: UInt32
    public var firstVertex: UInt32
    public var vertexCount: UInt32
    /// Index into `Model3DAsset.materials`; -1 is glTF's default material.
    public var material: Int32
    public var attributes: AttributeMask
    /// Triangles 2k and 2k+1 form quad k, each rotated so the quad's diagonal is the edge opposite its corner 1 (the
    /// wireframe leaves that edge out).
    public var quadPairs = false
}

/// A primitive copied out of the streams (`Model3DAsset.primitiveCopy`), indices local to it.
public struct PrimitiveCopy: Sendable, Equatable {
    public var positions: [SIMD3<Float>]
    public var normals: [SIMD3<Float>]?
    public var tangents: [SIMD4<Float>]?
    public var uv0: [SIMD2<Float>]?
    public var uv1: [SIMD2<Float>]?
    public var colors: [SIMD4<Float>]?
    public var indices: [UInt32]
    public var material: Int?
    public var name: String?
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

extension Model3DAsset {
    /// For quad-pair triangles (2k, 2k+1 share an edge, the quad's diagonal): emits every triangle's three indices,
    /// cyclically rotated (the winding kept) so the corner not on the diagonal is corner 1. Pairs are matched by
    /// position, so a primitive the loader split into separate vertices still counts. Emits nothing and returns false
    /// when the count is odd or any pair doesn't share exactly one edge (then the triangles are plain).
    static func rotateQuadPairs(_ indices: [UInt32], positions: [SIMD3<Float>], emit: (UInt32) -> Void) -> Bool {
        guard indices.count % 6 == 0, !indices.isEmpty else { return false }
        // Pass 1: for each triangle, which corner is off the shared edge.
        var off = [UInt8](repeating: 0, count: indices.count / 3)
        var t = 0
        while t < indices.count {
            let p0 = positions[Int(indices[t])], p1 = positions[Int(indices[t + 1])], p2 = positions[Int(indices[t + 2])]
            let q0 = positions[Int(indices[t + 3])], q1 = positions[Int(indices[t + 4])], q2 = positions[Int(indices[t + 5])]
            func onOther(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Bool {
                p == a || p == b || p == c
            }
            let inA = [onOther(p0, q0, q1, q2), onOther(p1, q0, q1, q2), onOther(p2, q0, q1, q2)]
            let inB = [onOther(q0, p0, p1, p2), onOther(q1, p0, p1, p2), onOther(q2, p0, p1, p2)]
            guard inA.filter({ $0 }).count == 2, inB.filter({ $0 }).count == 2,
                  let a = inA.firstIndex(of: false), let b = inB.firstIndex(of: false) else { return false }
            off[t / 3] = UInt8(a)
            off[t / 3 + 1] = UInt8(b)
            t += 6
        }
        // Pass 2: rotate (corner c to position 1: start at c + 2).
        for tri in 0..<off.count {
            let base = tri * 3, start = (Int(off[tri]) + 2) % 3
            emit(indices[base + start])
            emit(indices[base + (start + 1) % 3])
            emit(indices[base + (start + 2) % 3])
        }
        return true
    }
}
