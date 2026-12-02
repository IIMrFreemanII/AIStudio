import Foundation
import Render3D
import Retopo

/// `DIR/bench.json`: which targets and methods the bench covers.
public struct BenchConfig: Codable, Sendable, Equatable {
    public var targets: [Int] = [1500, 5000, 15000]
    /// nil = every folder under results/.
    public var methods: [String]?

    public init(targets: [Int] = [1500, 5000, 15000], methods: [String]? = nil) {
        self.targets = targets
        self.methods = methods
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        targets = try c.decodeIfPresent([Int].self, forKey: .targets) ?? [1500, 5000, 15000]
        methods = try c.decodeIfPresent([String].self, forKey: .methods)
    }

    /// Defaults when the file is missing or unreadable.
    public static func load(_ dir: URL) -> BenchConfig {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("bench.json")),
              let c = try? JSONDecoder().decode(BenchConfig.self, from: data) else { return BenchConfig() }
        return c
    }

    /// The method folder names to score: `methods`, or every folder under results/ (sorted), minus hidden ones and "work".
    public func resolvedMethods(in dir: URL) -> [String] {
        if let methods { return methods }
        let results = dir.appendingPathComponent("results")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: results.path)) ?? []
        return names.filter { name in
            var isDir: ObjCBool = false
            return !name.hasPrefix(".") && name != "work"
                && FileManager.default.fileExists(atPath: results.appendingPathComponent(name).path, isDirectory: &isDir)
                && isDir.boolValue
        }.sorted()
    }
}

/// Loads source models of a bench.
public enum BenchSource {
    /// `.obj` through `OBJ.read`; `.glb`/`.gltf` as one welded triangle mesh (all primitives, world space).
    public static func load(_ url: URL) throws -> PolyMesh {
        switch url.pathExtension.lowercased() {
        case "glb", "gltf":
            let asset = try GLTFLoader.load(contentsOf: url)
            let src = asset.mesh.positions
            var pos = [Float](); pos.reserveCapacity(src.count * 3)
            for p in src { pos.append(p.x); pos.append(p.y); pos.append(p.z) }
            let tris = asset.mesh.indices.map { Int32(bitPattern: $0) }
            return PolyMesh(positions: pos, triangles: tris).welded()
        default:
            return try OBJ.read(url)
        }
    }

    /// Model files under DIR/models, sorted by name.
    static func models(in dir: URL) -> [(name: String, url: URL)] {
        let folder = dir.appendingPathComponent("models")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { ["obj", "glb", "gltf"].contains($0.pathExtension.lowercased()) }
            .map { ($0.deletingPathExtension().lastPathComponent, $0) }
            .sorted { $0.name < $1.name }
    }
}
