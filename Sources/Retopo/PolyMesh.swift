import Foundation

/// Errors of the retopology library.
public enum RetopoError: Error, Equatable {
    case parse(String)
    case empty(String)
}

/// A polygon mesh in CSR layout: flat positions, per-face start offsets, and one shared vertex-index stream.
public struct PolyMesh: Sendable, Equatable {
    /// xyz packed, 3 floats per vertex.
    public var positions: [Float]
    /// faceCount + 1 entries, starts at 0.
    public var faceStart: [Int32]
    public var faceVerts: [Int32]

    public init(positions: [Float] = [], faceStart: [Int32] = [0], faceVerts: [Int32] = []) {
        self.positions = positions
        self.faceStart = faceStart
        self.faceVerts = faceVerts
    }

    public init(positions: [Float], triangles: [Int32]) {
        self.positions = positions
        let n = triangles.count / 3
        var starts = [Int32](repeating: 0, count: n + 1)
        for i in 0...n { starts[i] = Int32(i * 3) }
        self.faceStart = starts
        self.faceVerts = Array(triangles[0..<(n * 3)])
    }

    public var vertexCount: Int { positions.count / 3 }
    public var faceCount: Int { faceStart.count - 1 }

    @inline(__always)
    public func faceSize(_ f: Int) -> Int { Int(faceStart[f + 1] - faceStart[f]) }

    @inline(__always)
    public func position(_ v: Int) -> SIMD3<Float> {
        SIMD3(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2])
    }

    public mutating func appendFace(_ verts: some Collection<Int32>) {
        faceVerts.append(contentsOf: verts)
        faceStart.append(Int32(faceVerts.count))
    }

    /// Fan triangulation: a face of n vertices gives n-2 triangles (v0, vi, vi+1).
    public func triangulated() -> [Int32] {
        var total = 0
        for f in 0..<faceCount { total += max(0, faceSize(f) - 2) }
        var out = [Int32]()
        out.reserveCapacity(total * 3)
        for f in 0..<faceCount {
            let s = Int(faceStart[f]), e = Int(faceStart[f + 1])
            if e - s < 3 { continue }
            let v0 = faceVerts[s]
            for i in (s + 1)..<(e - 1) {
                out.append(v0); out.append(faceVerts[i]); out.append(faceVerts[i + 1])
            }
        }
        return out
    }

    public var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        let n = vertexCount
        if n == 0 { return (.zero, .zero) }
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        positions.withUnsafeBufferPointer { p in
            for v in 0..<n {
                let x = SIMD3<Float>(p[v * 3], p[v * 3 + 1], p[v * 3 + 2])
                lo = pointwiseMin(lo, x); hi = pointwiseMax(hi, x)
            }
        }
        return (lo, hi)
    }

    public var diagonal: Float {
        let b = bounds
        let d = b.max - b.min
        return (d * d).sum().squareRoot()
    }

    /// Merges vertices with identical positions (tolerance 0, exact bit equality) or within `tolerance`.
    public func welded(tolerance: Float = 0) -> PolyMesh {
        let n = vertexCount
        var remap = [Int32](repeating: -1, count: n)
        var rep = [Int32]()   // representative original vertex per new vertex
        rep.reserveCapacity(n)

        if tolerance <= 0 {
            struct Key: Hashable { var a: UInt32, b: UInt32, c: UInt32 }
            var map = [Key: Int32](minimumCapacity: n)
            for v in 0..<n {
                // normalise -0 to +0 so that they weld
                let x = positions[v * 3] + 0, y = positions[v * 3 + 1] + 0, z = positions[v * 3 + 2] + 0
                let k = Key(a: x.bitPattern, b: y.bitPattern, c: z.bitPattern)
                if let id = map[k] { remap[v] = id } else {
                    let id = Int32(rep.count)
                    map[k] = id; rep.append(Int32(v)); remap[v] = id
                }
            }
        } else {
            struct Cell: Hashable { var x: Int32, y: Int32, z: Int32 }
            var grid = [Cell: [Int32]](minimumCapacity: n)   // new vertex ids per cell
            let inv = 1 / tolerance
            let t2 = tolerance * tolerance
            @inline(__always) func cell(_ p: SIMD3<Float>) -> Cell {
                Cell(x: Int32(clamping: Int((p.x * inv).rounded(.down))),
                     y: Int32(clamping: Int((p.y * inv).rounded(.down))),
                     z: Int32(clamping: Int((p.z * inv).rounded(.down))))
            }
            for v in 0..<n {
                let p = position(v)
                let c = cell(p)
                var found: Int32 = -1
                search: for dx in Int32(-1)...1 {
                    for dy in Int32(-1)...1 {
                        for dz in Int32(-1)...1 {
                            let key = Cell(x: c.x &+ dx, y: c.y &+ dy, z: c.z &+ dz)
                            guard let ids = grid[key] else { continue }
                            for id in ids {
                                let d = position(Int(rep[Int(id)])) - p
                                if (d * d).sum() <= t2 { found = id; break search }
                            }
                        }
                    }
                }
                if found >= 0 { remap[v] = found } else {
                    let id = Int32(rep.count)
                    rep.append(Int32(v)); remap[v] = id
                    grid[c, default: []].append(id)
                }
            }
        }

        // remap faces, drop repeats and degenerate faces, then drop unused vertices
        var outStart = [Int32](); outStart.reserveCapacity(faceCount + 1); outStart.append(0)
        var outVerts = [Int32](); outVerts.reserveCapacity(faceVerts.count)
        for f in 0..<faceCount {
            let s = Int(faceStart[f]), e = Int(faceStart[f + 1])
            let base = outVerts.count
            for i in s..<e {
                let v = remap[Int(faceVerts[i])]
                if outVerts.count > base && outVerts[outVerts.count - 1] == v { continue }
                outVerts.append(v)
            }
            if outVerts.count - base > 1 && outVerts[outVerts.count - 1] == outVerts[base] { outVerts.removeLast() }
            if outVerts.count - base < 3 { outVerts.removeLast(outVerts.count - base); continue }
            outStart.append(Int32(outVerts.count))
        }
        var used = [Int32](repeating: -1, count: rep.count)
        var outPos = [Float](); outPos.reserveCapacity(rep.count * 3)
        var next: Int32 = 0
        for i in 0..<outVerts.count {
            let v = Int(outVerts[i])
            if used[v] < 0 {
                used[v] = next; next += 1
                let o = Int(rep[v]) * 3
                outPos.append(positions[o]); outPos.append(positions[o + 1]); outPos.append(positions[o + 2])
            }
            outVerts[i] = used[v]
        }
        return PolyMesh(positions: outPos, faceStart: outStart, faceVerts: outVerts)
    }
}
