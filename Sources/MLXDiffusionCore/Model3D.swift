import Foundation

/// What a 3D bundle's info.json (and a saved GLB's "aistudio.model3d" extras) says. Every field optional; unknown keys ignored.
public struct Model3DInfo: Codable, Sendable, Equatable {
    public var faces: Int?
    public var vertices: Int?
    public var textured: Bool?
    /// Extents in model units (x, y, z).
    public var size: [Double]?
    public var textureSize: Int?
    public var seed: Int?
    /// Quad count of a quad remesh (its `faces` stays the triangle count).
    public var quads: Int?
    /// The sides the shape was made from (["front"] or e.g. ["front", "left", "back", "right"]).
    public var pictureViews: [String]?
    /// "2.1" (one picture) or "2mv" (several views); nil when retextured from a mesh.
    public var shapeModel: String?

    public init(faces: Int? = nil, vertices: Int? = nil, textured: Bool? = nil, size: [Double]? = nil,
                textureSize: Int? = nil, seed: Int? = nil, quads: Int? = nil, pictureViews: [String]? = nil,
                shapeModel: String? = nil) {
        self.pictureViews = pictureViews
        self.shapeModel = shapeModel
        self.quads = quads
        self.faces = faces
        self.vertices = vertices
        self.textured = textured
        self.size = size
        self.textureSize = textureSize
        self.seed = seed
    }
}

/// A 3D model on disk: a GLB (what engines import) and, for viewing, the USDZ of the same model when there is one.
public struct Model3D: Sendable, Equatable {
    public var glb: URL
    public var usdz: URL?
    /// The picture it was made from (a bundle's input.png), when known.
    public var picture: URL?
    public var info: Model3DInfo

    public init(glb: URL, usdz: URL? = nil, picture: URL? = nil, info: Model3DInfo = .init()) {
        self.glb = glb
        self.usdz = usdz
        self.picture = picture
        self.info = info
    }

    /// A GLB file: checks the GLB header (throws `Model3DError.notGLB` otherwise), takes the USDZ beside it
    /// (same path with extension "usdz") when that file exists, and the info from the GLB's
    /// asset.extras[`GLBFile.infoKey`] JSON when present (else empty info).
    public static func load(glb: URL) throws -> Model3D {
        let data: Data
        do { data = try Data(contentsOf: glb, options: .mappedIfSafe) } catch { throw Model3DError.notGLB(glb.lastPathComponent) }
        let json: [String: Any]
        do { json = try GLBFile.json(of: data) } catch { throw Model3DError.notGLB(glb.lastPathComponent) }
        let sibling = glb.deletingPathExtension().appendingPathExtension("usdz")
        let usdz = FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
        var info = Model3DInfo()
        if let extras = (json["asset"] as? [String: Any])?["extras"] as? [String: Any],
           let text = extras[GLBFile.infoKey] as? String,
           let decoded = try? JSONDecoder().decode(Model3DInfo.self, from: Data(text.utf8)) {
            info = decoded
        }
        return Model3D(glb: glb, usdz: usdz, picture: nil, info: info)
    }
}

public enum Model3DBundle {
    public static let files = ["model.glb", "model.usdz", "input.png", "info.json"]

    /// Unpacks a 3D job's stored ZIP into `folder` (created if missing): every entry whose name is a plain file
    /// name (no "/" in it) is written into the folder. Returns the model: glb = folder/model.glb (throws
    /// `Model3DError.missing("model.glb")` when absent), usdz/picture when model.usdz / input.png were in it,
    /// info decoded from info.json (an undecodable or missing info.json gives empty info, not an error).
    public static func unpack(_ zip: URL, into folder: URL) throws -> Model3D {
        let entries = try StoredZip.read(zip)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var names = Set<String>()
        var infoData: Data?
        for entry in entries where !entry.name.contains("/") && !entry.name.isEmpty {
            try entry.data.write(to: folder.appendingPathComponent(entry.name), options: .atomic)
            names.insert(entry.name)
            if entry.name == "info.json" { infoData = entry.data }
        }
        guard names.contains("model.glb") else { throw Model3DError.missing("model.glb") }
        let info = infoData.flatMap { try? JSONDecoder().decode(Model3DInfo.self, from: $0) } ?? Model3DInfo()
        return Model3D(glb: folder.appendingPathComponent("model.glb"),
                       usdz: names.contains("model.usdz") ? folder.appendingPathComponent("model.usdz") : nil,
                       picture: names.contains("input.png") ? folder.appendingPathComponent("input.png") : nil,
                       info: info)
    }
}

/// Stored (uncompressed) ZIP archives.
public enum StoredZip {
    /// Writes a stored ZIP (method 0, no data descriptors, CRC-32 filled in, DOS date 1980-01-01).
    public static func write(_ entries: [(name: String, data: Data)], to url: URL) throws {
        var out = Data()
        var central = Data()
        func u16(_ v: Int, _ d: inout Data) { d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF)) }
        func u32(_ v: UInt32, _ d: inout Data) { for i in 0..<4 { d.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let offset = UInt32(out.count)
            let size = UInt32(entry.data.count)
            // Local header.
            u32(0x04034b50, &out); u16(20, &out); u16(0x0800, &out); u16(0, &out)
            u16(0, &out); u16(0x21, &out)            // time 0:00, date 1980-01-01
            u32(crc, &out); u32(size, &out); u32(size, &out)
            u16(name.count, &out); u16(0, &out)
            out.append(name); out.append(entry.data)
            // Central header.
            u32(0x02014b50, &central); u16(20, &central); u16(20, &central); u16(0x0800, &central); u16(0, &central)
            u16(0, &central); u16(0x21, &central)
            u32(crc, &central); u32(size, &central); u32(size, &central)
            u16(name.count, &central); u16(0, &central); u16(0, &central)
            u16(0, &central); u16(0, &central); u32(0, &central); u32(offset, &central)
            central.append(name)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        u32(0x06054b50, &out); u16(0, &out); u16(0, &out)
        u16(entries.count, &out); u16(entries.count, &out)
        u32(UInt32(central.count), &out); u32(cdOffset, &out); u16(0, &out)
        try out.write(to: url, options: .atomic)
    }

    public static func read(_ url: URL) throws -> [(name: String, data: Data)] {
        try read(Data(contentsOf: url))
    }

    /// Reads every file entry of a ZIP through its central directory. Only stored entries (method 0) are supported.
    public static func read(_ input: Data) throws -> [(name: String, data: Data)] {
        let data = Data(input)  // zero-based indices
        func bad(_ s: String) -> Model3DError { .badZip(s) }
        func u16(_ o: Int) throws -> Int {
            guard o >= 0, o + 2 <= data.count else { throw bad("the file is cut short") }
            return Int(data[o]) | Int(data[o + 1]) << 8
        }
        func u32(_ o: Int) throws -> UInt32 {
            guard o >= 0, o + 4 <= data.count else { throw bad("the file is cut short") }
            return UInt32(data[o]) | UInt32(data[o + 1]) << 8 | UInt32(data[o + 2]) << 16 | UInt32(data[o + 3]) << 24
        }
        guard data.count >= 22 else { throw bad("no end-of-directory record") }
        var eocd = -1
        var p = data.count - 22
        let lowest = max(0, data.count - 65557)
        while p >= lowest {
            if try u32(p) == 0x06054b50 { eocd = p; break }
            p -= 1
        }
        guard eocd >= 0 else { throw bad("no end-of-directory record") }
        let count = try u16(eocd + 10)
        let cdSize = try u32(eocd + 12)
        let cdOffset = try u32(eocd + 16)
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF { throw bad("ZIP64 isn't supported") }
        var pos = Int(cdOffset)
        var result: [(name: String, data: Data)] = []
        for _ in 0..<count {
            guard try u32(pos) == 0x02014b50 else { throw bad("the directory is damaged") }
            let method = try u16(pos + 10)
            let crc = try u32(pos + 16)
            let csize = try u32(pos + 20)
            let size = try u32(pos + 24)
            let nameLen = try u16(pos + 28)
            let extraLen = try u16(pos + 30)
            let commentLen = try u16(pos + 32)
            let localOffset = try u32(pos + 42)
            if csize == 0xFFFF_FFFF || size == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF { throw bad("ZIP64 isn't supported") }
            guard pos + 46 + nameLen <= data.count else { throw bad("the file is cut short") }
            let name = String(decoding: data[(pos + 46)..<(pos + 46 + nameLen)], as: UTF8.self)
            pos += 46 + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }
            if name.hasPrefix("/") || name.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
                throw bad("\(name) has an unsafe name")
            }
            guard method == 0 else { throw bad("\(name) is compressed") }
            guard csize == size else { throw bad("\(name) is compressed") }
            let lo = Int(localOffset)
            guard try u32(lo) == 0x04034b50 else { throw bad("the directory is damaged") }
            let start = lo + 30 + (try u16(lo + 26)) + (try u16(lo + 28))
            let end = start + Int(size)
            guard start <= data.count, end <= data.count else { throw bad("\(name) is cut short") }
            let bytes = Data(data[start..<end])
            guard crc32(bytes) == crc else { throw bad("\(name) fails its checksum") }
            result.append((name, bytes))
        }
        return result
    }

    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

/// glTF 2.0 binary files.
public enum GLBFile {
    /// The workflow graph JSON (same key as PNG metadata).
    public static let graphKey = "aistudio.graph"
    public static let nodeKey = "aistudio.node"
    /// `Model3DInfo` as JSON.
    public static let infoKey = "aistudio.model3d"

    private static let magic: UInt32 = 0x46546C67
    private static let jsonType: UInt32 = 0x4E4F534A

    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
    }

    private static func le(_ v: UInt32) -> Data { Data((0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) }) }

    /// Validates the header and first chunk; returns the zero-based data and the JSON chunk's range.
    private static func parse(_ input: Data) throws -> (data: Data, jsonRange: Range<Int>) {
        let data = Data(input)
        let name = "the file"
        guard data.count >= 20, u32(data, 0) == magic, u32(data, 4) == 2, Int(u32(data, 8)) == data.count,
              u32(data, 16) == jsonType else { throw Model3DError.notGLB(name) }
        let length = Int(u32(data, 12))
        guard 20 + length <= data.count else { throw Model3DError.notGLB(name) }
        return (data, 20..<(20 + length))
    }

    /// The parsed JSON chunk. Throws `Model3DError.notGLB` for a bad header/first chunk.
    public static func json(of data: Data) throws -> [String: Any] {
        let (d, range) = try parse(data)
        guard let obj = try? JSONSerialization.jsonObject(with: d[range]) as? [String: Any] else {
            throw Model3DError.notGLB("the file")
        }
        return obj
    }

    /// The same GLB with `values` set (as strings) in its JSON's asset.extras. Every following chunk is copied byte
    /// for byte; the JSON chunk is re-serialized and padded with spaces to a multiple of 4.
    public static func addingExtras(_ values: [String: String], to input: Data) throws -> Data {
        let (data, range) = try parse(input)
        var root = try json(of: data)
        var asset = root["asset"] as? [String: Any] ?? [:]
        var extras = asset["extras"] as? [String: Any] ?? [:]
        for (k, v) in values { extras[k] = v }
        asset["extras"] = extras
        root["asset"] = asset
        var body = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        while body.count % 4 != 0 { body.append(0x20) }
        let rest = data[range.upperBound...]
        var out = Data()
        out.append(le(magic)); out.append(le(2)); out.append(le(UInt32(20 + body.count + rest.count)))
        out.append(le(UInt32(body.count))); out.append(le(jsonType))
        out.append(body)
        out.append(rest)
        return out
    }

    /// asset.extras values that are strings, from a GLB file; empty for unreadable files or no extras.
    public static func extras(of url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let root = try? json(of: data),
              let extras = (root["asset"] as? [String: Any])?["extras"] as? [String: Any] else { return [:] }
        return extras.compactMapValues { $0 as? String }
    }
}

public enum Model3DError: LocalizedError, Equatable {
    /// The file name.
    case notGLB(String)
    case badZip(String)
    case missing(String)

    public var errorDescription: String? {
        switch self {
        case .notGLB(let name): "\(name) isn't a GLB file"
        case .badZip(let why): "the archive is damaged: \(why)"
        case .missing(let name): "the 3D bundle has no \(name)"
        }
    }
}
