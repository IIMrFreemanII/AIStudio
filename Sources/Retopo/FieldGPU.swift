import Foundation
import Metal

// Metal solver for the orientation field: the same level-by-level Gauss-Seidel as OrientationField.solveCPU.
// All levels are packed into one buffer per stream (struct of arrays, index*3 addressing for vectors) with a per-level
// range table on the CPU; all prolongations, iterations and colours of all levels go into ONE command buffer
// (one commit, one wait). Results match solveCPU to float rounding (kernels in Field.metal mirror the Swift code).
// Returns level-0 directions, or nil when it can't run (no GPU, no library, command buffer failed).

/// Swift twin of FieldSmoothParams in Field.metal (16 bytes; `startShift` = level index, see the kernel).
struct FieldSmoothParams {
    var first: UInt32
    var count: UInt32
    var lambda: Float
    var startShift: UInt32
}

/// Swift twin of FieldProlongParams in Field.metal (16 bytes).
struct FieldProlongParams {
    var fineOffset: UInt32
    var fineCount: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

private final class FieldGPUContext {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let smooth: MTLComputePipelineState
    let prolong: MTLComputePipelineState
    let lock = NSLock()

    static let shared: FieldGPUContext? = try? FieldGPUContext()

    struct Missing: Error {}

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw Missing() }
        let lib = try d.makeDefaultLibrary(bundle: .module)
        guard let fs = lib.makeFunction(name: "field_smooth"), let fp = lib.makeFunction(name: "field_prolong") else { throw Missing() }
        device = d
        queue = q
        smooth = try d.makeComputePipelineState(function: fs)
        prolong = try d.makeComputePipelineState(function: fp)
    }
}

enum FieldGPU {
    static func solve(_ h: FieldHierarchy, initial: [Float], options: FieldOptions) -> [Float]? {
        guard let ctx = FieldGPUContext.shared, !h.levels.isEmpty else { return nil }
        ctx.lock.lock()
        defer { ctx.lock.unlock() }

        let levels = h.levels
        let last = levels.count - 1
        guard initial.count == levels[last].count * 3 else { return nil }

        // Range tables and concatenated streams.
        var vOff = [Int](repeating: 0, count: levels.count + 1)
        for (i, L) in levels.enumerated() { vOff[i + 1] = vOff[i] + L.count }
        let total = vOff[levels.count]
        guard total < Int(Int32.max) / 3 else { return nil }

        var normals = [Float](), constraint = [Float](), guide = [Float](), guideWeight = [Float]()
        var adjStart = [Int32](), adj = [Int32](), adjWeight = [Float](), colorOrder = [Int32](), toCoarse = [Int32]()
        normals.reserveCapacity(total * 3); constraint.reserveCapacity(total * 3); guide.reserveCapacity(total * 3)
        guideWeight.reserveCapacity(total); colorOrder.reserveCapacity(total); toCoarse.reserveCapacity(total)
        adjStart.reserveCapacity(total + levels.count)
        for (li, L) in levels.enumerated() {
            let vo = Int32(vOff[li])
            let ao = Int32(adj.count)
            normals += L.normals; constraint += L.constraint; guide += L.guide; guideWeight += L.guideWeight
            adjWeight += L.adjWeight
            for s in L.adjStart { adjStart.append(s + ao) }
            for a in L.adj { adj.append(a + vo) }
            for o in L.colorOrder { colorOrder.append(o + vo) }
            if li < last {
                let co = Int32(vOff[li + 1])
                for c in L.toCoarse { toCoarse.append(c + co) }
            }
        }
        if toCoarse.isEmpty { toCoarse = [0] }   // Metal buffers can't be empty

        // Coarsest level: initial directions, constraints applied on top (as solveCPU does).
        var q0 = [Float](repeating: 0, count: total * 3)
        let top = levels[last]
        let topBase = vOff[last] * 3
        for v in 0..<top.count * 3 { q0[topBase + v] = initial[v] }
        for v in 0..<top.count where top.constraint[v * 3] != 0 || top.constraint[v * 3 + 1] != 0 || top.constraint[v * 3 + 2] != 0 {
            for d in 0..<3 { q0[topBase + v * 3 + d] = top.constraint[v * 3 + d] }
        }

        func buf<T>(_ a: [T]) -> MTLBuffer? {
            a.withUnsafeBytes { ctx.device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 4), options: .storageModeShared) }
        }
        guard let bN = buf(normals), let bQ = buf(q0), let bC = buf(constraint), let bG = buf(guide),
              let bGW = buf(guideWeight), let bS = buf(adjStart), let bA = buf(adj), let bW = buf(adjWeight),
              let bO = buf(colorOrder), let bT = buf(toCoarse),
              let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }

        let smoothTG = min(ctx.smooth.maxTotalThreadsPerThreadgroup, 256)
        let prolongTG = min(ctx.prolong.maxTotalThreadsPerThreadgroup, 256)
        let iterations = max(options.iterations, 0)

        for li in stride(from: last, through: 0, by: -1) {
            let L = levels[li]
            if li < last && L.count > 0 {
                enc.setComputePipelineState(ctx.prolong)
                var p = FieldProlongParams(fineOffset: UInt32(vOff[li]), fineCount: UInt32(L.count))
                enc.setBytes(&p, length: MemoryLayout<FieldProlongParams>.stride, index: 0)
                enc.setBuffer(bQ, offset: 0, index: 1)
                enc.setBuffer(bN, offset: 0, index: 2)
                enc.setBuffer(bT, offset: 0, index: 3)
                enc.setBuffer(bC, offset: 0, index: 4)
                enc.dispatchThreads(MTLSize(width: L.count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: prolongTG, height: 1, depth: 1))
            }
            guard iterations > 0 else { continue }
            enc.setComputePipelineState(ctx.smooth)
            enc.setBuffer(bQ, offset: 0, index: 1)
            enc.setBuffer(bN, offset: 0, index: 2)
            enc.setBuffer(bS, offset: 0, index: 3)
            enc.setBuffer(bA, offset: 0, index: 4)
            enc.setBuffer(bW, offset: 0, index: 5)
            enc.setBuffer(bC, offset: 0, index: 6)
            enc.setBuffer(bO, offset: 0, index: 7)
            enc.setBuffer(bG, offset: 0, index: 8)
            enc.setBuffer(bGW, offset: 0, index: 9)
            let colors = L.colorStart.count - 1
            for _ in 0..<iterations {
                for c in 0..<colors {
                    let lo = Int(L.colorStart[c]), hi = Int(L.colorStart[c + 1])
                    if hi <= lo { continue }
                    var p = FieldSmoothParams(first: UInt32(vOff[li] + lo), count: UInt32(hi - lo),
                                              lambda: 1, startShift: UInt32(li))
                    enc.setBytes(&p, length: MemoryLayout<FieldSmoothParams>.stride, index: 0)
                    enc.dispatchThreads(MTLSize(width: hi - lo, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: smoothTG, height: 1, depth: 1))
                }
            }
        }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }

        let n0 = levels[0].count * 3
        return Array(UnsafeBufferPointer(start: bQ.contents().assumingMemoryBound(to: Float.self), count: n0))
    }
}
