import Foundation
import Metal
import simd

/// A marker over the model (a pin): a small unlit sphere sitting on the surface at `position`, moved out along
/// `normal` by 0.8 of its radius so raised parts don't hide it.
public struct Marker3D: Sendable, Equatable {
    public var position: SIMD3<Float>; public var normal: SIMD3<Float>; public var color: SIMD4<Float>  // linear
    /// Multiplies the radius (1 = the default marker size).
    public var scale: Float = 1
    public init(position: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD4<Float>, scale: Float = 1) {
        self.scale = scale
        self.position = position
        self.normal = normal
        self.color = color
    }

    /// The radius markers get by default: the model's bounding radius × 0.018 (a unit radius when there's no
    /// model).
    public static func defaultRadius(boundsRadius: Float) -> Float {
        (boundsRadius > 0 ? boundsRadius : 1) * 0.018
    }

    /// How far a marker's centre sits out along its normal, as a fraction of its radius.
    static let lift: Float = 0.8
}

/// One row of the marker instance table, 32 bytes: the centre (already lifted off the surface), the radius and the
/// linear colour. Mirrors `MarkerGPU` in Shaders/PBR.metal. The alpha of the colour is not used (markers are opaque).
struct MarkerGPU: Equatable {
    var center: Float3
    var radius: Float
    var color: SIMD4<Float>
}

/// The marker sphere: an icosphere of radius 1 (2 subdivisions: 162 vertices, 320 triangles, counter-clockwise
/// outside), one positions buffer and one index buffer, made once per device (`PBRResources`).
final class MarkerMesh: @unchecked Sendable {
    let positions: any MTLBuffer
    let indices: any MTLBuffer
    let indexCount: Int

    /// The icosphere as plain arrays (CPU side, for the buffers and the tests).
    static func icosphere(subdivisions: Int = 2) -> (positions: [Float3], indices: [UInt16]) {
        let t = (1 + Float(5).squareRoot()) / 2
        var points: [SIMD3<Float>] = [
            SIMD3(-1, t, 0), SIMD3(1, t, 0), SIMD3(-1, -t, 0), SIMD3(1, -t, 0),
            SIMD3(0, -1, t), SIMD3(0, 1, t), SIMD3(0, -1, -t), SIMD3(0, 1, -t),
            SIMD3(t, 0, -1), SIMD3(t, 0, 1), SIMD3(-t, 0, -1), SIMD3(-t, 0, 1),
        ].map { simd_normalize($0) }
        var faces: [UInt16] = [
            0, 11, 5, 0, 5, 1, 0, 1, 7, 0, 7, 10, 0, 10, 11,
            1, 5, 9, 5, 11, 4, 11, 10, 2, 10, 7, 6, 7, 1, 8,
            3, 9, 4, 3, 4, 2, 3, 2, 6, 3, 6, 8, 3, 8, 9,
            4, 9, 5, 2, 4, 11, 6, 2, 10, 8, 6, 7, 9, 8, 1,
        ]
        for _ in 0..<subdivisions {
            var midpoints: [UInt32: UInt16] = [:]
            func midpoint(_ a: UInt16, _ b: UInt16) -> UInt16 {
                let key = UInt32(min(a, b)) << 16 | UInt32(max(a, b))
                if let m = midpoints[key] { return m }
                points.append(simd_normalize(points[Int(a)] + points[Int(b)]))
                let m = UInt16(points.count - 1)
                midpoints[key] = m
                return m
            }
            var next = [UInt16]()
            next.reserveCapacity(faces.count * 4)
            for f in stride(from: 0, to: faces.count, by: 3) {
                let a = faces[f], b = faces[f + 1], c = faces[f + 2]
                let ab = midpoint(a, b), bc = midpoint(b, c), ca = midpoint(c, a)
                next += [a, ab, ca, b, bc, ab, c, ca, bc, ab, bc, ca]
            }
            faces = next
        }
        // Wind every triangle counter-clockwise seen from outside (the points are on the unit sphere).
        for f in stride(from: 0, to: faces.count, by: 3) {
            let a = points[Int(faces[f])], b = points[Int(faces[f + 1])], c = points[Int(faces[f + 2])]
            if simd_dot(simd_cross(b - a, c - a), a + b + c) < 0 { faces.swapAt(f + 1, f + 2) }
        }
        return (points.map(Float3.init), faces)
    }

    init(device: RenderDevice) throws {
        let mesh = Self.icosphere()
        guard let p = mesh.positions.withUnsafeBytes({
                  device.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }),
              let i = mesh.indices.withUnsafeBytes({
                  device.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
              }) else {
            throw Render3DError.resource("marker mesh")
        }
        positions = p
        indices = i
        indexCount = mesh.indices.count
        device.makeResident([p, i])
    }
}

/// The marker instance table on the GPU: one `MarkerGPU` row per marker in one grow-only buffer (doubling), owned by
/// whoever draws (a view, an offscreen renderer). Filled when the markers change, not every frame; the caller makes
/// sure the GPU is idle first, since the buffer is overwritten in place. A class only because it owns a GPU
/// lifetime.
final class MarkerInstances {
    private let device: RenderDevice
    private(set) var buffer: (any MTLBuffer)?
    private(set) var capacity = 0
    private(set) var count = 0

    init(device: RenderDevice) { self.device = device }

    deinit {
        if let buffer { device.evict([buffer]) }
    }

    /// Writes one row per marker straight into the buffer (no temporary array): the centre lifted along the normal
    /// by `Marker3D.lift` × `radius`, then the radius (× the marker's scale) and colour.
    func update(_ markers: [Marker3D], radius: Float) throws {
        count = markers.count
        guard count > 0 else { return }
        if count > capacity {
            var newCapacity = max(capacity, 16)
            while newCapacity < count { newCapacity *= 2 }
            guard let b = device.device.makeBuffer(length: newCapacity * MemoryLayout<MarkerGPU>.stride,
                                                   options: .storageModeShared) else {
                count = 0
                throw Render3DError.resource("marker buffer")
            }
            device.makeResident([b])
            if let old = buffer { device.evict([old]) }
            buffer = b
            capacity = newCapacity
        }
        let rows = buffer!.contents().bindMemory(to: MarkerGPU.self, capacity: capacity)
        markers.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let m = src[i]
                let len = simd_length(m.normal)
                let n = len > 1e-12 ? m.normal / len : .zero
                let r = radius * m.scale
                rows[i] = MarkerGPU(center: Float3(m.position + n * (Marker3D.lift * r)), radius: r, color: m.color)
            }
        }
    }
}
