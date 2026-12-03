import Foundation
import Metal
import simd

/// World-space line segments over the model (an overlay: unlit, drawn after the opaque pass like markers). Plain
/// value data in flat streams: 6 floats and one colour per segment.
public struct Lines3D: Sendable, Equatable {
    /// 6 floats per segment: a.xyz, b.xyz (world / model space, like markers).
    public var positions: [Float]
    /// One RGBA8 per segment (r in the low byte), linear colour. See `rgba8`.
    public var colors: [UInt32]
    /// Width in points (scaled by the backing scale factor in the view).
    public var width: Float
    /// true: hidden parts are drawn too, at 35 % alpha.
    public var xray: Bool

    public init(positions: [Float] = [], colors: [UInt32] = [], width: Float = 1.5, xray: Bool = false) {
        self.positions = positions
        self.colors = colors
        self.width = width
        self.xray = xray
    }

    /// The number of segments (one colour each; a segment without positions is not drawn).
    public var count: Int { colors.count }

    /// Packs a linear colour into RGBA8 (r in the low byte): clamps to 0...1 and rounds.
    public static func rgba8(_ c: SIMD4<Float>) -> UInt32 {
        func byte(_ v: Float) -> UInt32 {
            // NaN clamps to 0.
            let x = v.isNaN ? 0 : min(max(v, 0), 1)
            return UInt32((x * 255).rounded())
        }
        return byte(c.x) | byte(c.y) << 8 | byte(c.z) << 16 | byte(c.w) << 24
    }

    /// The alpha of hidden parts in x-ray mode.
    static let xrayAlpha: Float = 0.35
}

/// One row of the line instance table, 32 bytes: the two endpoints, the packed colour and a pad. Mirrors `LineGPU` in
/// Shaders/PBR.metal.
struct LineGPU: Equatable {
    var a: Float3
    var b: Float3
    var color: UInt32
    var pad: Float = 0
}

/// What the line shaders need per pass (16 bytes): the target size in pixels and the line width in pixels. Mirrors
/// `LineParamsGPU` in Shaders/PBR.metal.
struct LineParamsGPU: Equatable {
    var viewport: SIMD2<Float>
    var width: Float
    var pad: Float = 0
}

/// The line instance table on the GPU: one `LineGPU` row per segment in one grow-only buffer (doubling), owned by
/// whoever draws (a view, an offscreen renderer), like `MarkerInstances`. Filled when the lines change, not every
/// frame; the caller makes sure the GPU is idle first, since the buffer is overwritten in place.
final class LineInstances {
    private let device: RenderDevice
    private(set) var buffer: (any MTLBuffer)?
    private(set) var capacity = 0
    private(set) var count = 0
    /// The width in points and the x-ray flag of the lines last uploaded.
    private(set) var width: Float = 1.5
    private(set) var xray = false

    init(device: RenderDevice) { self.device = device }

    deinit {
        if let buffer { device.evict([buffer]) }
    }

    /// Writes one row per segment straight into the buffer (no temporary array).
    func update(_ lines: Lines3D) throws {
        width = lines.width
        xray = lines.xray
        count = min(lines.colors.count, lines.positions.count / 6)
        guard count > 0 else { return }
        if count > capacity {
            var newCapacity = max(capacity, 64)
            while newCapacity < count { newCapacity *= 2 }
            guard let b = device.device.makeBuffer(length: newCapacity * MemoryLayout<LineGPU>.stride,
                                                   options: .storageModeShared) else {
                count = 0
                throw Render3DError.resource("line buffer")
            }
            device.makeResident([b])
            if let old = buffer { device.evict([old]) }
            buffer = b
            capacity = newCapacity
        }
        let rows = buffer!.contents().bindMemory(to: LineGPU.self, capacity: capacity)
        lines.positions.withUnsafeBufferPointer { p in
            lines.colors.withUnsafeBufferPointer { c in
                for i in 0..<count {
                    let k = i * 6
                    rows[i] = LineGPU(a: Float3(p[k], p[k + 1], p[k + 2]),
                                      b: Float3(p[k + 3], p[k + 4], p[k + 5]), color: c[i])
                }
            }
        }
    }
}
