import Foundation

/// Writes a GLB as a Wavefront OBJ with its MTL and textures. A primitive marked `extras.quadPairs` (a quad remesh:
/// triangles 2k and 2k+1 are quad k as (a,b,c) + (a,c,d)) is written as real quads.
///
/// Only triangle primitives (mode 4) are read, and node transforms are ignored: every mesh is written in its own space.
/// Images given by URI are skipped; embedded ones (bufferView) are written beside the OBJ.
public enum Model3DOBJ {
    public struct Summary: Sendable, Equatable {
        public let files: [URL]
        public let quads: Int
        public let triangles: Int
    }

    private struct Reader {
        let json: [String: Any]
        let bin: Data

        var accessors: [[String: Any]] { json["accessors"] as? [[String: Any]] ?? [] }
        var views: [[String: Any]] { json["bufferViews"] as? [[String: Any]] ?? [] }

        /// Where an accessor's elements start, their stride, count and component type.
        func layout(_ index: Int, elementSize: (Int, Int) -> Int) -> (offset: Int, stride: Int, count: Int, type: Int, comps: Int)? {
            let acc = accessors
            guard index >= 0, index < acc.count, let a = acc.indices.contains(index) ? acc[index] : nil,
                  let count = a["count"] as? Int, let type = a["componentType"] as? Int,
                  let bv = a["bufferView"] as? Int, bv >= 0, bv < views.count else { return nil }
            let comps = Self.components(a["type"] as? String)
            let view = views[bv]
            let base = (view["byteOffset"] as? Int ?? 0) + (a["byteOffset"] as? Int ?? 0)
            let size = elementSize(type, comps)
            let stride = (view["byteStride"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? size
            guard size > 0, count == 0 || base + (count - 1) * stride + size <= bin.count else { return nil }
            return (base, stride, count, type, comps)
        }

        static func components(_ t: String?) -> Int {
            switch t { case "SCALAR": 1; case "VEC2": 2; case "VEC3": 3; case "VEC4": 4; default: 0 }
        }

        static func size(_ type: Int, _ comps: Int) -> Int {
            switch type { case 5120, 5121: comps; case 5122, 5123: 2 * comps; case 5125, 5126: 4 * comps; default: 0 }
        }

        /// Float elements (VEC2 / VEC3) as one flat array.
        func floats(_ index: Int, comps want: Int) -> [Float]? {
            guard let l = layout(index, elementSize: Self.size), l.type == 5126, l.comps == want else { return nil }
            var out = [Float](repeating: 0, count: l.count * want)
            bin.withUnsafeBytes { raw in
                for i in 0..<l.count {
                    let p = l.offset + i * l.stride
                    for c in 0..<want { out[i * want + c] = Float(bitPattern: raw.loadUnaligned(fromByteOffset: p + 4 * c, as: UInt32.self).littleEndian) }
                }
            }
            return out
        }

        func indices(_ index: Int) -> [UInt32]? {
            guard let l = layout(index, elementSize: Self.size), l.comps == 1 else { return nil }
            var out = [UInt32](repeating: 0, count: l.count)
            bin.withUnsafeBytes { raw in
                for i in 0..<l.count {
                    let p = l.offset + i * l.stride
                    switch l.type {
                    case 5121: out[i] = UInt32(raw[p])
                    case 5123: out[i] = UInt32(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self).littleEndian)
                    default: out[i] = raw.loadUnaligned(fromByteOffset: p, as: UInt32.self).littleEndian
                    }
                }
            }
            return out
        }

        /// An embedded image's bytes and file extension.
        func image(_ index: Int) -> (data: Data, ext: String)? {
            guard let images = json["images"] as? [[String: Any]], index >= 0, index < images.count,
                  let bv = images[index]["bufferView"] as? Int, bv >= 0, bv < views.count else { return nil }
            let view = views[bv]
            let start = view["byteOffset"] as? Int ?? 0
            guard let length = view["byteLength"] as? Int, start + length <= bin.count else { return nil }
            let mime = images[index]["mimeType"] as? String ?? "image/png"
            return (bin.subdata(in: start..<(start + length)), mime == "image/jpeg" ? "jpg" : "png")
        }

        func imageIndex(ofTexture t: Int) -> Int? {
            guard let textures = json["textures"] as? [[String: Any]], t >= 0, t < textures.count else { return nil }
            return textures[t]["source"] as? Int
        }
    }

    /// Reads the JSON and BIN chunks of a GLB.
    private static func chunks(_ data: Data, name: String) throws -> ([String: Any], Data) {
        func u32(_ o: Int) -> Int {
            Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24
        }
        guard data.count >= 20, u32(0) == 0x46546C67, u32(4) == 2 else { throw Model3DError.notGLB(name) }
        var json: [String: Any]?
        var bin = Data()
        var o = 12
        while o + 8 <= data.count {
            let length = u32(o), type = u32(o + 4)
            guard o + 8 + length <= data.count else { throw Model3DError.notGLB(name) }
            let body = data.subdata(in: (o + 8)..<(o + 8 + length))
            if type == 0x4E4F534A { json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
            else if type == 0x004E4942, bin.isEmpty { bin = body }
            o += 8 + length + (4 - length % 4) % 4
        }
        guard let json else { throw Model3DError.notGLB(name) }
        return (json, bin)
    }

    /// Writes `obj` (and `<stem>.mtl`, plus the material textures) beside it from the GLB at `glb`.
    public static func write(glb: URL, to obj: URL) throws -> Summary {
        let data: Data
        do { data = try Data(contentsOf: glb, options: .mappedIfSafe) } catch { throw Model3DError.notGLB(glb.lastPathComponent) }
        let (json, bin) = try chunks(data, name: glb.lastPathComponent)
        let r = Reader(json: json, bin: bin)
        let folder = obj.deletingLastPathComponent()
        // The MTL and textures are named without whitespace: `mtllib` takes a space-separated list of files and many
        // readers split `map_Kd` lines on spaces too ("Treasure chest v3" → "Treasure_chest_v3.mtl").
        let stem = obj.deletingPathExtension().lastPathComponent
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: "_")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var text = ""
        text.reserveCapacity(1 << 20)
        text += "# Exported by AIStudio\nmtllib \(stem).mtl\n"
        var files: [URL] = [obj]
        var quads = 0, triangles = 0
        var vBase = 1, tBase = 1, nBase = 1
        var usedMaterials: [Int] = []

        let materials = json["materials"] as? [[String: Any]] ?? []
        func materialName(_ i: Int) -> String { "material_\(i)" }

        for mesh in json["meshes"] as? [[String: Any]] ?? [] {
            for prim in mesh["primitives"] as? [[String: Any]] ?? [] {
                guard (prim["mode"] as? Int ?? 4) == 4, let attrs = prim["attributes"] as? [String: Int],
                      let pos = attrs["POSITION"], let p = r.floats(pos, comps: 3) else { continue }
                let nrm = attrs["NORMAL"].flatMap { r.floats($0, comps: 3) }
                let uv = attrs["TEXCOORD_0"].flatMap { r.floats($0, comps: 2) }
                let vCount = p.count / 3
                let idx: [UInt32]
                if let i = prim["indices"] as? Int {
                    guard let decoded = r.indices(i) else { continue }
                    idx = decoded
                } else {
                    idx = (0..<UInt32(vCount)).map { $0 }
                }
                let triCount = idx.count / 3
                let pairs = (prim["extras"] as? [String: Any])?["quadPairs"] as? Bool == true && triCount % 2 == 0

                if let m = prim["material"] as? Int, m >= 0, m < materials.count {
                    if !usedMaterials.contains(m) { usedMaterials.append(m) }
                    text += "usemtl \(materialName(m))\n"
                }
                for i in 0..<vCount { text += "v \(p[3 * i]) \(p[3 * i + 1]) \(p[3 * i + 2])\n" }
                if let uv { for i in 0..<(uv.count / 2) { text += "vt \(uv[2 * i]) \(1 - uv[2 * i + 1])\n" } }
                if let nrm { for i in 0..<(nrm.count / 3) { text += "vn \(nrm[3 * i]) \(nrm[3 * i + 1]) \(nrm[3 * i + 2])\n" } }
                let hasT = uv != nil && uv!.count / 2 == vCount, hasN = nrm != nil && nrm!.count / 3 == vCount

                func ref(_ v: UInt32) -> String {
                    let i = Int(v)
                    let a = vBase + i
                    switch (hasT, hasN) {
                    case (true, true): return "\(a)/\(tBase + i)/\(nBase + i)"
                    case (true, false): return "\(a)/\(tBase + i)"
                    case (false, true): return "\(a)//\(nBase + i)"
                    default: return "\(a)"
                    }
                }
                if pairs {
                    for k in 0..<(triCount / 2) {
                        let a = idx[6 * k], b = idx[6 * k + 1], c = idx[6 * k + 2], d = idx[6 * k + 5]
                        text += "f \(ref(a)) \(ref(b)) \(ref(c)) \(ref(d))\n"
                    }
                    quads += triCount / 2
                } else {
                    for t in 0..<triCount { text += "f \(ref(idx[3 * t])) \(ref(idx[3 * t + 1])) \(ref(idx[3 * t + 2]))\n" }
                    triangles += triCount
                }
                vBase += vCount
                if hasT { tBase += vCount }
                if hasN { nBase += vCount }
            }
        }
        try text.write(to: obj, atomically: true, encoding: .utf8)

        // Materials and their embedded images.
        var mtl = "# Exported by AIStudio\n"
        let suffixed = usedMaterials.count > 1
        for m in usedMaterials {
            let mat = materials[m]
            let tag = suffixed ? "_\(m)" : ""
            let pbr = mat["pbrMetallicRoughness"] as? [String: Any] ?? [:]
            let kd = (pbr["baseColorFactor"] as? [Double]).flatMap { $0.count >= 3 ? $0 : nil } ?? [1, 1, 1]
            mtl += "newmtl \(materialName(m))\nKd \(kd[0]) \(kd[1]) \(kd[2])\n"
            func put(_ texture: Any?, _ suffix: String) -> String? {
                guard let t = (texture as? [String: Any])?["index"] as? Int, let ii = r.imageIndex(ofTexture: t),
                      let img = r.image(ii) else { return nil }
                let name = "\(stem)_\(suffix)\(tag).\(img.ext)"
                let url = folder.appendingPathComponent(name)
                do { try img.data.write(to: url, options: .atomic) } catch { return nil }
                if !files.contains(url) { files.append(url) }
                return name
            }
            if let f = put(pbr["baseColorTexture"], "basecolor") { mtl += "map_Kd \(f)\n" }
            if let f = put(mat["normalTexture"], "normal") { mtl += "norm \(f)\nmap_Bump \(f)\n" }
            if let f = put(pbr["metallicRoughnessTexture"], "metalrough") {
                mtl += "# metallicRoughness (glTF: G roughness, B metallic): \(f)\n"
            }
        }
        let mtlURL = folder.appendingPathComponent("\(stem).mtl")
        try mtl.write(to: mtlURL, atomically: true, encoding: .utf8)
        files.insert(mtlURL, at: 1)
        return Summary(files: files, quads: quads, triangles: triangles)
    }
}
