import Foundation
import simd

// Shared data for the UV unwrap (UVUnwrap.swift), the texture bake (Bake.swift, Bake.metal) and the GLB writer
// (GLBWriter.swift). Everything is flat streams (struct of arrays, Int32 indices); textures are 8-bit, rows top to
// bottom. UVs follow glTF: u to the right, v down, (0, 0) = the top-left corner of the image, so texel row
// y covers v in [y / height, (y + 1) / height).

/// An 8-bit image: `channels` (1…4) interleaved bytes per pixel, rows top to bottom.
public struct TextureImage: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var channels: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, channels: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * channels, "TextureImage: pixels must be width × height × channels")
        self.width = width; self.height = height; self.channels = channels; self.pixels = pixels
    }

    /// Every pixel set to `fill` (count = channels).
    public init(width: Int, height: Int, fill: [UInt8]) {
        var p = [UInt8](); p.reserveCapacity(width * height * fill.count)
        for _ in 0..<(width * height) { p.append(contentsOf: fill) }
        self.init(width: width, height: height, channels: fill.count, pixels: p)
    }
}

// MARK: unwrap

public struct UnwrapOptions: Sendable, Equatable {
    /// Degrees: every face of a chart stays within this angle of the chart's mean normal.
    public var maxChartAngle: Float = 60
    /// Charts with fewer faces merge into a neighbouring chart when that chart's cone allows (else they stay).
    public var minChartFaces = 4
    /// × sqrt(total surface area): a face joins a chart only within this distance of the seed face's centre, so long
    /// parts (a sword blade) split into pieces instead of one chart as long as the atlas (bench: sword fill 0.05).
    public var maxChartSize: Float = 0.35
    /// Atlas texels per side the packing targets (the bake normally uses the same size).
    public var size = 2048
    /// Empty texels between charts in the packed atlas.
    public var padding = 4
    public init() {}
}

/// One UV per face corner (parallel to `PolyMesh.faceVerts`), glTF convention, inside [0, 1]².
public struct UVLayout: Sendable, Equatable {
    public var uvs: [Float]              // 2 per corner
    public var chartOfFace: [Int32]      // per face
    public var chartCount: Int
    public init(uvs: [Float] = [], chartOfFace: [Int32] = [], chartCount: Int = 0) {
        self.uvs = uvs; self.chartOfFace = chartOfFace; self.chartCount = chartCount
    }
}

public struct UnwrapReport: Sendable, Codable, Equatable {
    public var charts = 0
    public var lscmCharts = 0            // flattened by LSCM
    public var projectedCharts = 0       // LSCM flipped a triangle, so the chart fell back to planar projection
    public var flippedTriangles = 0      // in the final layout (0 expected)
    public var fill = 0.0                // fraction of the atlas square covered by faces
    public var angleDistortion = 0.0     // area-weighted mean σmax/σmin of the 3D → UV map per triangle (1 = conformal)
    public var areaDistortion = 0.0      // area-weighted mean max(r, 1/r), r = triangle UV/3D area ÷ total UV/3D area
    public var seconds = 0.0
    public init() {}
}

// MARK: bake

/// The detailed model a bake reads from: a glTF-style triangle soup with per-vertex attributes and its material.
public struct BakeSource: Sendable {
    public var positions: [Float]        // 3 per vertex
    public var normals: [Float]          // 3 per vertex; empty = area-weighted smooth normals are computed
    public var uvs: [Float]              // 2 per vertex, glTF convention; empty = untextured (factors only)
    public var tangents: [Float]         // 4 per vertex (xyz, handedness w); empty = generated when normalMap is set
    public var triangles: [Int32]
    public var baseColor: TextureImage?          // RGB or RGBA, sRGB bytes
    public var baseColorFactor = SIMD4<Float>(1, 1, 1, 1)
    public var metallicRoughness: TextureImage?  // glTF: G = roughness, B = metallic
    public var metallicFactor: Float = 1
    public var roughnessFactor: Float = 1
    public var normalMap: TextureImage?          // tangent space, glTF (B = cross(N, T) · w, green up in the image)
    public var normalScale: Float = 1

    public init(positions: [Float], normals: [Float] = [], uvs: [Float] = [], tangents: [Float] = [], triangles: [Int32]) {
        self.positions = positions; self.normals = normals; self.uvs = uvs; self.tangents = tangents
        self.triangles = triangles
    }
}

public struct BakeOptions: Sendable, Equatable {
    /// Texels per side of every baked map.
    public var size = 2048
    /// Ray reach on each side of the low-poly surface (absolute); nil = 2 % of the source's bounding diagonal.
    public var cage: Float? = nil
    public var useGPU = true
    /// Bake the source's shading normals (and its normal map) into a tangent-space normal map.
    public var normalMap = true
    /// Split the low-poly's vertex normals across edges sharper than this many degrees (hard edges); nil = smooth everywhere.
    public var hardAngle: Float? = nil
    /// Write plain triangles (each quad split along its shorter diagonal, no quad-pair flag), for game engines.
    public var triangles = false
    public init() {}
}

public struct BakeReport: Sendable, Codable, Equatable {
    public var size = 0
    public var coveredTexels = 0         // texels inside a low-poly triangle
    public var rayHits = 0               // covered texels a ray found the source for
    public var fallbacks = 0             // covered texels that used the closest source point instead (no ray hit)
    public var gpu = false               // rays traced on Metal
    public var rasterSeconds = 0.0, raySeconds = 0.0, shadeSeconds = 0.0, padSeconds = 0.0, seconds = 0.0
    public init() {}
}

/// A low-poly model ready to write: one vertex per (position, chart) pair, triangles in quad pairs when
/// `quadPairs` (triangles 2k and 2k + 1 are quad k as (a, b, c) and (a, c, d)), textures from the bake.
public struct BakedModel: Sendable {
    public var positions: [Float]        // 3 per vertex
    public var normals: [Float]          // 3 per vertex (smooth across chart seams)
    public var tangents: [Float]         // 4 per vertex, glTF (bitangent = cross(N, T) · w points up the image)
    public var uvs: [Float]              // 2 per vertex, glTF convention
    public var triangles: [Int32]
    public var quadPairs = false
    public var baseColor: TextureImage?          // RGBA, sRGB bytes
    public var metallicRoughness: TextureImage?  // RGB: R = 255, G = roughness, B = metallic
    public var normalMap: TextureImage?          // RGB, tangent space
    public init(positions: [Float] = [], normals: [Float] = [], tangents: [Float] = [], uvs: [Float] = [],
                triangles: [Int32] = [], quadPairs: Bool = false) {
        self.positions = positions; self.normals = normals; self.tangents = tangents; self.uvs = uvs
        self.triangles = triangles; self.quadPairs = quadPairs
    }
}
