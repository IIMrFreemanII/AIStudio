import Foundation

/// The glTF 2.0 JSON, only the parts the loader reads. Keys we don't know are ignored; the KHR_* extensions we
/// support are typed. Every field is optional so a missing key never fails the decode (the loader checks what it needs).
struct GLTFDocument: Decodable {
    struct Asset: Decodable {
        var version: String?
    }

    struct Scene: Decodable {
        var name: String?
        var nodes: [Int]?
    }

    struct Node: Decodable {
        var name: String?
        var children: [Int]?
        var mesh: Int?
        var matrix: [Float]?
        var translation: [Float]?
        var rotation: [Float]?
        var scale: [Float]?
    }

    struct Mesh: Decodable {
        var name: String?
        var primitives: [Primitive]?
    }

    struct Primitive: Decodable {
        var attributes: [String: Int]?
        var indices: Int?
        var material: Int?
        var mode: Int?
        var extras: PrimitiveExtras?
    }

    /// A primitive's `extras`, which may be any JSON: only AIStudio's `quadPairs` flag is read (triangles 2k and 2k+1
    /// form quad k, written by the server's quad remesh), and nothing in it ever fails the decode.
    struct PrimitiveExtras: Decodable {
        var quadPairs = false
        private enum Keys: String, CodingKey { case quadPairs }
        init(from decoder: Decoder) {
            quadPairs = ((try? decoder.container(keyedBy: Keys.self))
                .flatMap { try? $0.decodeIfPresent(Bool.self, forKey: .quadPairs) }) ?? false
        }
    }

    struct Accessor: Decodable {
        struct Sparse: Decodable {
            struct Indices: Decodable {
                var bufferView: Int?
                var byteOffset: Int?
                var componentType: Int?
            }

            struct Values: Decodable {
                var bufferView: Int?
                var byteOffset: Int?
            }

            var count: Int?
            var indices: Indices?
            var values: Values?
        }

        var bufferView: Int?
        var byteOffset: Int?
        var componentType: Int?
        var normalized: Bool?
        var count: Int?
        var type: String?
        var sparse: Sparse?
    }

    struct BufferView: Decodable {
        var buffer: Int?
        var byteOffset: Int?
        var byteLength: Int?
        var byteStride: Int?
    }

    struct Buffer: Decodable {
        var uri: String?
        var byteLength: Int?
    }

    struct Image: Decodable {
        var name: String?
        var uri: String?
        var mimeType: String?
        var bufferView: Int?
    }

    struct Sampler: Decodable {
        var magFilter: Int?
        var minFilter: Int?
        var wrapS: Int?
        var wrapT: Int?
    }

    struct Texture: Decodable {
        struct Extensions: Decodable {
            struct WebP: Decodable { var source: Int? }
            var EXT_texture_webp: WebP?
        }

        var sampler: Int?
        var source: Int?
        var extensions: Extensions?
    }

    /// A textureInfo / normalTextureInfo / occlusionTextureInfo (they share one shape).
    struct TextureInfo: Decodable {
        struct Extensions: Decodable {
            struct Transform: Decodable {
                var offset: [Float]?
                var rotation: Float?
                var scale: [Float]?
                var texCoord: Int?
            }

            var KHR_texture_transform: Transform?
        }

        var index: Int?
        var texCoord: Int?
        /// Normal textures only.
        var scale: Float?
        /// Occlusion textures only.
        var strength: Float?
        var extensions: Extensions?
    }

    struct Material: Decodable {
        struct PBR: Decodable {
            var baseColorFactor: [Float]?
            var baseColorTexture: TextureInfo?
            var metallicFactor: Float?
            var roughnessFactor: Float?
            var metallicRoughnessTexture: TextureInfo?
        }

        struct Extensions: Decodable {
            struct EmissiveStrength: Decodable { var emissiveStrength: Float? }
            struct Unlit: Decodable {}
            struct Clearcoat: Decodable {
                var clearcoatFactor: Float?
                var clearcoatTexture: TextureInfo?
                var clearcoatRoughnessFactor: Float?
                var clearcoatRoughnessTexture: TextureInfo?
                var clearcoatNormalTexture: TextureInfo?
            }

            struct Transmission: Decodable {
                var transmissionFactor: Float?
                var transmissionTexture: TextureInfo?
            }

            struct IOR: Decodable { var ior: Float? }
            struct Volume: Decodable {
                var thicknessFactor: Float?
                var thicknessTexture: TextureInfo?
                var attenuationDistance: Float?
                var attenuationColor: [Float]?
            }

            struct Sheen: Decodable {
                var sheenColorFactor: [Float]?
                var sheenColorTexture: TextureInfo?
                var sheenRoughnessFactor: Float?
                var sheenRoughnessTexture: TextureInfo?
            }

            struct Specular: Decodable {
                var specularFactor: Float?
                var specularTexture: TextureInfo?
                var specularColorFactor: [Float]?
                var specularColorTexture: TextureInfo?
            }

            var KHR_materials_emissive_strength: EmissiveStrength?
            var KHR_materials_unlit: Unlit?
            var KHR_materials_clearcoat: Clearcoat?
            var KHR_materials_transmission: Transmission?
            var KHR_materials_ior: IOR?
            var KHR_materials_volume: Volume?
            var KHR_materials_sheen: Sheen?
            var KHR_materials_specular: Specular?
        }

        var name: String?
        var pbrMetallicRoughness: PBR?
        var normalTexture: TextureInfo?
        var occlusionTexture: TextureInfo?
        var emissiveTexture: TextureInfo?
        var emissiveFactor: [Float]?
        var alphaMode: String?
        var alphaCutoff: Float?
        var doubleSided: Bool?
        var extensions: Extensions?
    }

    var asset: Asset?
    var extensionsRequired: [String]?
    var scene: Int?
    var scenes: [Scene]?
    var nodes: [Node]?
    var meshes: [Mesh]?
    var materials: [Material]?
    var textures: [Texture]?
    var images: [Image]?
    var samplers: [Sampler]?
    var accessors: [Accessor]?
    var bufferViews: [BufferView]?
    var buffers: [Buffer]?
}
