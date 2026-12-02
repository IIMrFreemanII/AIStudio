import Foundation

/// Writes a `BakedModel` as a binary glTF 2.0 file: one mesh, one triangle primitive, one PBR material with the baked
/// textures as PNG. `extras.quadPairs` marks the primitive when its triangles come in quad pairs (Render3D draws the
/// quad wireframe from it).
public enum GLBWriter {
    public enum WriteError: Error, LocalizedError, Equatable {
        case emptyGeometry
        case badStreamLength(String)
        case pngEncodeFailed(String)
        public var errorDescription: String? {
            switch self {
            case .emptyGeometry: return "The baked model has no vertices or triangles."
            case .badStreamLength(let s): return "The baked model's \(s) stream doesn't match its vertex count."
            case .pngEncodeFailed(let s): return "The \(s) texture couldn't be encoded as PNG."
            }
        }
    }

    public static func write(_ model: BakedModel, to url: URL, name: String = "retopo",
                             assetExtras: [String: String] = [:]) throws {
        try data(model, name: name, assetExtras: assetExtras).write(to: url, options: .atomic)
    }

    public static func data(_ model: BakedModel, name: String = "retopo",
                            assetExtras: [String: String] = [:]) throws -> Data {
        let n = model.positions.count / 3
        guard n > 0, model.positions.count % 3 == 0, !model.triangles.isEmpty, model.triangles.count % 3 == 0 else {
            throw WriteError.emptyGeometry
        }
        if model.normals.count != n * 3 { throw WriteError.badStreamLength("normal") }
        if !model.tangents.isEmpty && model.tangents.count != n * 4 { throw WriteError.badStreamLength("tangent") }
        if !model.uvs.isEmpty && model.uvs.count != n * 2 { throw WriteError.badStreamLength("uv") }

        var bin = Data()
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        func addView(_ bytes: Data, target: Int?) -> Int {
            while bin.count % 4 != 0 { bin.append(0) }
            var v: [String: Any] = ["buffer": 0, "byteOffset": bin.count, "byteLength": bytes.count]
            if let target { v["target"] = target }
            views.append(v)
            bin.append(bytes)
            return views.count - 1
        }
        func floatBytes(_ a: [Float]) -> Data { a.withUnsafeBufferPointer { Data(buffer: $0) } }  // little endian host
        func addFloats(_ a: [Float], type: String, comps: Int, bounds: Bool = false) -> Int {
            let view = addView(floatBytes(a), target: 34962)
            var acc: [String: Any] = ["bufferView": view, "componentType": 5126, "count": a.count / comps, "type": type]
            if bounds {
                var lo = [Double](repeating: .infinity, count: 3), hi = [Double](repeating: -.infinity, count: 3)
                for i in 0..<(a.count / 3) { for c in 0..<3 { lo[c] = min(lo[c], Double(a[i * 3 + c])); hi[c] = max(hi[c], Double(a[i * 3 + c])) } }
                acc["min"] = lo; acc["max"] = hi
            }
            accessors.append(acc)
            return accessors.count - 1
        }

        var attributes: [String: Any] = [:]
        attributes["POSITION"] = addFloats(model.positions, type: "VEC3", comps: 3, bounds: true)
        attributes["NORMAL"] = addFloats(model.normals, type: "VEC3", comps: 3)
        if !model.tangents.isEmpty { attributes["TANGENT"] = addFloats(model.tangents, type: "VEC4", comps: 4) }
        if !model.uvs.isEmpty { attributes["TEXCOORD_0"] = addFloats(model.uvs, type: "VEC2", comps: 2) }
        let indexView = addView(model.triangles.withUnsafeBufferPointer { Data(buffer: $0) }, target: 34963)
        accessors.append(["bufferView": indexView, "componentType": 5125, "count": model.triangles.count, "type": "SCALAR"])
        let indexAccessor = accessors.count - 1

        // Textures: one image per map, one texture per image, one shared sampler.
        var images: [[String: Any]] = [], textures: [[String: Any]] = []
        func addTexture(_ image: TextureImage?, _ label: String) throws -> Int? {
            guard let image else { return nil }
            guard let png = PNGCodec.encode(image) else { throw WriteError.pngEncodeFailed(label) }
            images.append(["bufferView": addView(png, target: nil), "mimeType": "image/png", "name": label])
            textures.append(["sampler": 0, "source": images.count - 1, "name": label])
            return textures.count - 1
        }
        let base = try addTexture(model.baseColor, "baseColor")
        let mr = try addTexture(model.metallicRoughness, "metallicRoughness")
        let normal = try addTexture(model.normalMap, "normal")

        var pbr: [String: Any] = ["metallicFactor": mr == nil ? 0 : 1, "roughnessFactor": 1]
        if let base { pbr["baseColorTexture"] = ["index": base] }
        if let mr { pbr["metallicRoughnessTexture"] = ["index": mr] }
        var material: [String: Any] = ["name": name, "pbrMetallicRoughness": pbr]
        if let normal { material["normalTexture"] = ["index": normal] }

        var primitive: [String: Any] = ["attributes": attributes, "indices": indexAccessor, "mode": 4, "material": 0]
        if model.quadPairs { primitive["extras"] = ["quadPairs": true] }

        var asset: [String: Any] = ["version": "2.0", "generator": "AIStudio Retopo"]
        if !assetExtras.isEmpty { asset["extras"] = assetExtras }
        var root: [String: Any] = [
            "asset": asset,
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["name": name, "mesh": 0]],
            "meshes": [["name": name, "primitives": [primitive]]],
            "materials": [material],
            "accessors": accessors,
            "bufferViews": views,
            "buffers": [["byteLength": bin.count]],
        ]
        if !images.isEmpty {
            root["images"] = images
            root["textures"] = textures
            root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 10497, "wrapT": 10497]]
        }
        var json = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        while json.count % 4 != 0 { json.append(0x20) }
        while bin.count % 4 != 0 { bin.append(0) }

        var out = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { out.append(contentsOf: $0) } }
        u32(0x4654_6C67); u32(2); u32(12 + 8 + json.count + 8 + bin.count)
        u32(json.count); u32(0x4E4F_534A); out.append(json)
        u32(bin.count); u32(0x004E_4942); out.append(bin)
        return out
    }
}
