import Foundation

/// What can go wrong loading a glTF / GLB file. Each case reads as one plain sentence in `errorDescription`.
public enum GLTFError: Error, LocalizedError, Equatable {
    /// Bad magic bytes, or a GLB cut off before its chunks end.
    case notGLB
    /// `asset.version` isn't 2.x.
    case unsupportedVersion(String)
    /// Malformed JSON, an index out of range, a bad accessor, and so on (the text says what).
    case invalid(String)
    /// The file requires an extension the loader can't do (Draco, meshopt, ...).
    case unsupportedExtension(String)
    /// An external buffer or image isn't next to the file.
    case missingFile(String)

    public var errorDescription: String? {
        switch self {
        case .notGLB: return "This isn't a valid GLB file: the header is wrong or the file is cut off."
        case .unsupportedVersion(let v): return "This glTF file is version \(v), and only glTF 2.x can be loaded."
        case .invalid(let why): return "This glTF file is invalid: \(why)."
        case .unsupportedExtension(let name): return "This model needs the glTF extension \(name), which isn't supported."
        case .missingFile(let name): return "The model refers to \(name), which couldn't be found next to it."
        }
    }
}

/// Reads glTF 2.0 files (.glb and .gltf) into a `Model3DAsset`. No GPU work: the result is plain arrays.
public enum GLTFLoader {
    /// A .glb (recognised by its magic bytes, whatever the extension) or a .gltf (JSON; external files are looked up
    /// next to `url`).
    public static func load(contentsOf url: URL) throws -> Model3DAsset {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw GLTFError.missingFile(url.lastPathComponent) }
        let directory = url.deletingLastPathComponent()
        if hasGLBMagic(data) {
            let parts = try splitGLB(data)
            return try GLTFConverter(json: parts.json, bin: parts.bin, baseURL: directory).convert()
        }
        return try load(gltfJSON: data, baseURL: directory)
    }

    /// A GLB held in memory. External buffers or images can't be found (there's no folder to look in).
    public static func load(glb data: Data) throws -> Model3DAsset {
        let parts = try splitGLB(data)
        return try GLTFConverter(json: parts.json, bin: parts.bin, baseURL: nil).convert()
    }

    /// glTF JSON. `baseURL` is the folder external buffers and images are looked up in (nil: only data: URIs work).
    public static func load(gltfJSON data: Data, baseURL: URL?) throws -> Model3DAsset {
        try GLTFConverter(json: data, bin: nil, baseURL: baseURL).convert()
    }

    // MARK: GLB container

    private static let magic: UInt32 = 0x4654_6C67
    private static let jsonChunk: UInt32 = 0x4E4F_534A
    private static let binChunk: UInt32 = 0x004E_4942

    private static func hasGLBMagic(_ data: Data) -> Bool {
        data.count >= 4 && readU32(data, 0) == magic
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    /// Splits a GLB into its JSON chunk and (optional) BIN chunk.
    private static func splitGLB(_ data: Data) throws -> (json: Data, bin: Data?) {
        guard data.count >= 12, readU32(data, 0) == magic else { throw GLTFError.notGLB }
        let version = readU32(data, 4)
        guard version == 2 else { throw GLTFError.unsupportedVersion(String(version)) }
        let total = Int(readU32(data, 8))
        guard total >= 12, total <= data.count else { throw GLTFError.notGLB }

        var json: Data?
        var bin: Data?
        var offset = 12
        while offset + 8 <= total {
            let length = Int(readU32(data, offset))
            let type = readU32(data, offset + 4)
            let start = offset + 8
            guard length <= total - start else { throw GLTFError.notGLB }
            let from = data.startIndex + start
            let chunk = data.subdata(in: from..<(from + length))
            if json == nil {
                // The JSON chunk must come first.
                guard type == jsonChunk else { throw GLTFError.notGLB }
                json = chunk
            } else if type == binChunk, bin == nil {
                bin = chunk
            }
            offset = start + ((length + 3) & ~3)
        }
        guard let json else { throw GLTFError.notGLB }
        return (json, bin)
    }
}
