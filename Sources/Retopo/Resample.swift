import Foundation
import simd

public struct ResampleOptions: Sendable, Equatable {
    /// Absolute target edge length; 0 = derived from `targetVertices`.
    public var targetEdgeLength: Float = 0
    public var targetVertices = 10_000
    public var iterations = 5
    /// Degrees; an interior edge whose two triangle normals differ by more than this is a feature edge. 0 = no features.
    public var sharpAngle: Float = 0
    /// Snap moved vertices back onto the reference surface after each relaxation.
    public var project = true
    /// Relative target edge length per input vertex (× targetEdgeLength); nil = even. Carried through splits
    /// (midpoint average) and collapses; `isotropicSized` returns the output's.
    public var sizes: [Float]? = nil
    public init() {}
}

public struct ResampleReport: Sendable, Codable, Equatable {
    public var edgeLength: Float = 0            // the target L
    public var splits = 0, collapses = 0, flips = 0
    public var inputTriangles = 0, outputVertices = 0, outputTriangles = 0
    public var edgeLengthMean: Float = 0
    public var edgeLengthCV: Float = 0          // standard deviation / mean of all edge lengths
    public var minAngleP1: Float = 0            // 1st percentile of each triangle's smallest angle, degrees
    public var regularShare: Float = 0          // percent of interior vertices with valence 6
    public var seconds = 0.0
    public init() {}
}

/// Isotropic remeshing (Botsch and Kobbelt): split long edges, collapse short ones, flip toward valence 6, relax
/// tangentially. Every step is a batch pass: pick operations whose triangles don't overlap, apply them all by rewriting
/// the triangle array, then rebuild the adjacency once. Features are found by the dihedral test on the current mesh
/// at the start of each pass (not tracked through the operations).
public enum Resampler {
    public static func isotropic(_ mesh: TriMesh, reference: SurfaceIndex? = nil,
                                 options: ResampleOptions = .init()) -> (mesh: TriMesh, report: ResampleReport) {
        let r = isotropicSized(mesh, reference: reference, options: options)
        return (r.mesh, r.report)
    }

    /// `isotropic` that also returns the relative size per output vertex (all 1 without `options.sizes`).
    public static func isotropicSized(_ mesh: TriMesh, reference: SurfaceIndex? = nil, options: ResampleOptions = .init())
        -> (mesh: TriMesh, report: ResampleReport, sizes: [Float]) {
        let t0 = Date()
        var report = ResampleReport()
        var m = mesh
        var sizes = options.sizes ?? []
        if sizes.count != m.vertexCount { sizes = [] }
        if m.liveTriangleCount != m.triangleSlots || m.vertexCorner.contains(-1) {
            let (c, remap) = m.compactedWithRemap()
            m = c
            if !sizes.isEmpty { sizes = Remesher.remapped(sizes, remap, count: c.vertexCount) }
        }
        report.inputTriangles = m.triangleSlots
        guard m.triangleSlots > 0 else {
            report.seconds = Date().timeIntervalSince(t0)
            return (m, report, [Float](repeating: 1, count: m.vertexCount))
        }

        var L = options.targetEdgeLength
        if L <= 0 {
            var area: Double = 0
            for t in 0..<m.triangleSlots {
                let p0 = m.position(m.tris[t * 3]), p1 = m.position(m.tris[t * 3 + 1]), p2 = m.position(m.tris[t * 3 + 2])
                area += Double(length(cross(p1 - p0, p2 - p0))) * 0.5
            }
            L = Float((2 * area / (3.0.squareRoot() * Double(max(options.targetVertices, 4)))).squareRoot())
        }
        report.edgeLength = L

        var index = reference
        if options.project && index == nil { index = SurfaceIndex(positions: m.positions, triangles: m.tris) }
        let work = Remesher(mesh: m, L: L, sharpAngle: options.sharpAngle)
        work.size = sizes
        for _ in 0..<max(options.iterations, 0) {
            // A flip after each split round: splitting long slivers (fans of thin triangles) without flips makes more
            // long edges than it removes and the count can grow without end.
            for _ in 0..<8 { if work.splitRound() == 0 { break }; _ = work.flipRound() }
            for _ in 0..<8 { if work.collapseRound() == 0 { break } }
            for _ in 0..<8 { if work.flipRound() == 0 { break } }
            work.relax(reference: options.project ? index : nil)
        }
        let (out, remap) = work.mesh.compactedWithRemap()
        let outSizes = work.size.isEmpty ? [Float](repeating: 1, count: out.vertexCount)
                                         : Remesher.remapped(work.size, remap, count: out.vertexCount)
        report.splits = work.splits; report.collapses = work.collapses; report.flips = work.flips
        report.outputVertices = out.vertexCount
        report.outputTriangles = out.triangleSlots
        let q = quality(out)
        report.edgeLengthMean = q.edgeLengthMean; report.edgeLengthCV = q.edgeLengthCV
        report.minAngleP1 = q.minAngleP1; report.regularShare = q.regularShare
        report.seconds = Date().timeIntervalSince(t0)
        return (out, report, outSizes)
    }

    /// The quality numbers of a mesh (the report's last five fields minus seconds), for tests and the bench.
    public static func quality(_ mesh: TriMesh) -> (edgeLengthMean: Float, edgeLengthCV: Float, minAngleP1: Float, regularShare: Float) {
        let nv = mesh.vertexCount
        var valence = [Int32](repeating: 0, count: nv)
        var boundary = [Bool](repeating: false, count: nv)
        var sum = 0.0, sum2 = 0.0
        var edges = 0
        var c = 0
        while c < mesh.tris.count {
            if mesh.tris[c] >= 0 {
                let o = mesh.opposite[c]
                if o < 0 || Int(o) > c {
                    let ci = Int32(c)
                    let a = mesh.tris[Int(TriMesh.next(ci))], b = mesh.tris[Int(TriMesh.prev(ci))]
                    let l = Double(length(mesh.position(a) - mesh.position(b)))
                    sum += l; sum2 += l * l; edges += 1
                    valence[Int(a)] += 1; valence[Int(b)] += 1
                    if o < 0 { boundary[Int(a)] = true; boundary[Int(b)] = true }
                }
            }
            c += 1
        }
        var mean = 0.0, cv = 0.0
        if edges > 0 {
            mean = sum / Double(edges)
            let variance = max(0, sum2 / Double(edges) - mean * mean)
            cv = mean > 0 ? variance.squareRoot() / mean : 0
        }
        var angles = [Float]()
        angles.reserveCapacity(mesh.triangleSlots)
        var t = 0
        while t < mesh.tris.count {
            if mesh.tris[t] >= 0 {
                let p0 = mesh.position(mesh.tris[t]), p1 = mesh.position(mesh.tris[t + 1]), p2 = mesh.position(mesh.tris[t + 2])
                var smallest = Float.pi
                for i in 0..<3 {
                    let p = i == 0 ? p0 : (i == 1 ? p1 : p2)
                    let q = i == 0 ? p1 : (i == 1 ? p2 : p0)
                    let r = i == 0 ? p2 : (i == 1 ? p0 : p1)
                    let e1 = q - p, e2 = r - p
                    let d = length(e1) * length(e2)
                    smallest = min(smallest, d > 0 ? acos(max(-1, min(1, dot(e1, e2) / d))) : 0)
                }
                angles.append(smallest * 180 / .pi)
            }
            t += 3
        }
        var p1 = Float(0)
        if !angles.isEmpty {
            angles.sort()
            p1 = angles[Int((Double(angles.count - 1) * 0.01).rounded())]
        }
        var interior = 0, regular = 0
        for v in 0..<nv where mesh.vertexCorner[v] >= 0 && !boundary[v] {
            interior += 1
            if valence[v] == 6 { regular += 1 }
        }
        let share = interior > 0 ? Float(regular) * 100 / Float(interior) : 0
        return (Float(mean), Float(cv), p1, share)
    }
}

/// Working state of one remesh: the mesh plus preallocated per-pass arrays that are reused between passes.
final class Remesher {
    var mesh: TriMesh
    let L: Float
    /// Relative target size per vertex (empty = all 1): an edge's target is L × the mean of its ends.
    var size = [Float]()

    @inline(__always) func edgeScale(_ a: Int32, _ b: Int32) -> Float {
        size.isEmpty ? 1 : 0.5 * (size[Int(a)] + size[Int(b)])
    }

    static func remapped(_ values: [Float], _ remap: [Int32], count: Int) -> [Float] {
        var out = [Float](repeating: 1, count: count)
        for v in 0..<min(values.count, remap.count) where remap[v] >= 0 { out[Int(remap[v])] = values[v] }
        return out
    }
    let sharpCos: Float?
    var splits = 0, collapses = 0, flips = 0

    // per pass, from prepare()
    var triNormal = [Float]()       // unit, 3 per triangle
    var triArea = [Float]()
    var featureCorner = [UInt8]()   // 1 on both corners of a feature edge
    var boundaryCount = [UInt8](), featureCount = [UInt8](), lineCount = [UInt8]()
    var vClass = [UInt8]()          // 0 free, 1 boundary line, 2 feature line, 3 fixed
    var lineNbr = [Int32]()         // two line neighbours per vertex
    var valence = [Int32]()
    // scratch
    var touched = [Bool]()
    var stamp = [Int32]()
    var stampValue: Int32 = 0
    var fanA = [Int32](), fanB = [Int32]()

    init(mesh: TriMesh, L: Float, sharpAngle: Float) {
        self.mesh = mesh
        self.L = L
        self.sharpCos = sharpAngle > 0 ? cos(sharpAngle * .pi / 180) : nil
        fanA.reserveCapacity(32); fanB.reserveCapacity(32)
    }

    @inline(__always) static func fill<T>(_ a: inout [T], _ n: Int, _ v: T) {
        a.removeAll(keepingCapacity: true)
        a.append(contentsOf: repeatElement(v, count: n))
    }

    @inline(__always) func addLine(_ v: Int, _ other: Int32) {
        let k = Int(lineCount[v])
        if k < 2 { lineNbr[v * 2 + k] = other }
        lineCount[v] += 1
    }

    /// Corners (one per triangle) around v, in swing order, into buf.
    func fan(_ v: Int32, _ buf: inout [Int32]) {
        buf.removeAll(keepingCapacity: true)
        let start = mesh.vertexCorner[Int(v)]
        if start < 0 { return }
        var c = start
        let cap = mesh.tris.count
        while buf.count <= cap {
            buf.append(c)
            c = mesh.swing(c)
            if c < 0 || c == start { break }
        }
    }

    // MARK: prepare

    func prepare() {
        let nt = mesh.triangleSlots, nv = mesh.vertexCount
        Remesher.fill(&triNormal, nt * 3, 0)
        Remesher.fill(&triArea, nt, 0)
        for t in 0..<nt where mesh.tris[t * 3] >= 0 {
            let p0 = mesh.position(mesh.tris[t * 3]), p1 = mesh.position(mesh.tris[t * 3 + 1]), p2 = mesh.position(mesh.tris[t * 3 + 2])
            let cr = cross(p1 - p0, p2 - p0)
            let len = length(cr)
            triArea[t] = len * 0.5
            if len > 0 {
                triNormal[t * 3] = cr.x / len; triNormal[t * 3 + 1] = cr.y / len; triNormal[t * 3 + 2] = cr.z / len
            }
        }
        Remesher.fill(&featureCorner, mesh.tris.count, 0)
        Remesher.fill(&boundaryCount, nv, 0)
        Remesher.fill(&featureCount, nv, 0)
        Remesher.fill(&lineCount, nv, 0)
        Remesher.fill(&lineNbr, nv * 2, -1)
        Remesher.fill(&valence, nv, 0)
        for c in 0..<mesh.tris.count where mesh.tris[c] >= 0 {
            let ci = Int32(c)
            let o = Int(mesh.opposite[c])
            let a = mesh.tris[Int(TriMesh.next(ci))], b = mesh.tris[Int(TriMesh.prev(ci))]
            if o < 0 {
                valence[Int(a)] += 1; valence[Int(b)] += 1
                boundaryCount[Int(a)] += 1; boundaryCount[Int(b)] += 1
                addLine(Int(a), b); addLine(Int(b), a)
            } else if o > c {
                valence[Int(a)] += 1; valence[Int(b)] += 1
                if let sc = sharpCos {
                    let t1 = c / 3, t2 = o / 3
                    let d = triNormal[t1 * 3] * triNormal[t2 * 3] + triNormal[t1 * 3 + 1] * triNormal[t2 * 3 + 1]
                        + triNormal[t1 * 3 + 2] * triNormal[t2 * 3 + 2]
                    if d < sc {
                        featureCorner[c] = 1; featureCorner[o] = 1
                        featureCount[Int(a)] += 1; featureCount[Int(b)] += 1
                        addLine(Int(a), b); addLine(Int(b), a)
                    }
                }
            }
        }
        Remesher.fill(&vClass, nv, 3)
        for v in 0..<nv where mesh.vertexCorner[v] >= 0 {
            let bc = boundaryCount[v], fc = featureCount[v]
            if bc > 0 { vClass[v] = (fc == 0 && bc == 2) ? 1 : 3 } else { vClass[v] = fc == 0 ? 0 : (fc == 2 ? 2 : 3) }
        }
    }

    // MARK: split

    /// Splits edges longer than 4/3·L at the midpoint, a set of edges with disjoint triangles per call.
    func splitRound() -> Int {
        let n0 = mesh.tris.count
        Remesher.fill(&touched, n0 / 3, false)
        let maxLen2 = (4 * L / 3) * (4 * L / 3)
        var count = 0
        for c in 0..<n0 {
            if mesh.tris[c] < 0 { continue }
            let o = Int(mesh.opposite[c])
            if o >= 0 && o < c { continue }
            let t1 = c / 3
            if touched[t1] { continue }
            let t2 = o >= 0 ? o / 3 : -1
            if t2 >= 0 && touched[t2] { continue }
            let ci = Int32(c)
            let a = mesh.tris[Int(TriMesh.next(ci))], b = mesh.tris[Int(TriMesh.prev(ci))]
            let pa = mesh.position(a), pb = mesh.position(b)
            let es = edgeScale(a, b)
            if length_squared(pa - pb) <= maxLen2 * es * es { continue }
            touched[t1] = true
            if t2 >= 0 { touched[t2] = true }
            let m = Int32(mesh.vertexCount)
            let mid = (pa + pb) * 0.5
            mesh.positions.append(mid.x); mesh.positions.append(mid.y); mesh.positions.append(mid.z)
            if !size.isEmpty { size.append(es) }
            let p1 = mesh.tris[c]
            // (p1, a, b) -> (p1, a, m) + (p1, m, b)
            mesh.tris[t1 * 3] = p1; mesh.tris[t1 * 3 + 1] = a; mesh.tris[t1 * 3 + 2] = m
            mesh.tris.append(p1); mesh.tris.append(m); mesh.tris.append(b)
            if o >= 0 {
                let p2 = mesh.tris[o]
                // (p2, b, a) -> (p2, b, m) + (p2, m, a)
                mesh.tris[t2 * 3] = p2; mesh.tris[t2 * 3 + 1] = b; mesh.tris[t2 * 3 + 2] = m
                mesh.tris.append(p2); mesh.tris.append(m); mesh.tris.append(a)
            }
            count += 1
        }
        if count > 0 { mesh.buildAdjacency(); splits += count }
        return count
    }

    // MARK: collapse

    func collapseRound() -> Int {
        prepare()
        let n0 = mesh.tris.count
        Remesher.fill(&touched, n0 / 3, false)
        if stamp.count < mesh.vertexCount { stamp.append(contentsOf: repeatElement(0, count: mesh.vertexCount - stamp.count)) }
        let minLen2 = (0.8 * L) * (0.8 * L)
        var count = 0
        for c in 0..<n0 where mesh.tris[c] >= 0 {
            let o = Int(mesh.opposite[c])
            if o >= 0 && o < c { continue }
            if touched[c / 3] || (o >= 0 && touched[o / 3]) { continue }
            let ci = Int32(c)
            let a = mesh.tris[Int(TriMesh.next(ci))], b = mesh.tris[Int(TriMesh.prev(ci))]
            let es = edgeScale(a, b)
            if length_squared(mesh.position(a) - mesh.position(b)) >= minLen2 * es * es { continue }
            if tryCollapse(c, o, a, b) { count += 1 }
        }
        if count > 0 {
            collapses += count
            if size.isEmpty { mesh = mesh.compacted() } else {
                let (c, remap) = mesh.compactedWithRemap()
                size = Remesher.remapped(size, remap, count: c.vertexCount)
                mesh = c
            }
        }
        return count
    }

    func tryCollapse(_ c: Int, _ o: Int, _ a: Int32, _ b: Int32) -> Bool {
        let ca = vClass[Int(a)], cb = vClass[Int(b)]
        if ca == 3 || cb == 3 { return false }
        let pa = mesh.position(a), pb = mesh.position(b)
        var keep = a, remove = b
        var p = (pa + pb) * 0.5
        if ca != 0 && cb != 0 {
            let ok = (o < 0 && ca == 1 && cb == 1) || (featureCorner[c] == 1 && ca == 2 && cb == 2)
            if !ok { return false }
        } else if ca != 0 {
            p = pa
        } else if cb != 0 {
            keep = b; remove = a; p = pb
        }
        fan(keep, &fanA)
        fan(remove, &fanB)
        for cc in fanA where touched[Int(cc) / 3] { return false }
        for cc in fanB where touched[Int(cc) / 3] { return false }
        // link condition
        stampValue += 2
        let s = stampValue
        for cc in fanA {
            stamp[Int(mesh.tris[Int(TriMesh.next(cc))])] = s
            stamp[Int(mesh.tris[Int(TriMesh.prev(cc))])] = s
        }
        var common = 0
        for cc in fanB {
            let w0 = mesh.tris[Int(TriMesh.next(cc))], w1 = mesh.tris[Int(TriMesh.prev(cc))]
            if w0 != keep && stamp[Int(w0)] == s { stamp[Int(w0)] = s + 1; common += 1 }
            if w1 != keep && stamp[Int(w1)] == s { stamp[Int(w1)] = s + 1; common += 1 }
        }
        if common != (o < 0 ? 1 : 2) { return false }
        // geometry of the surviving triangles
        let t1 = c / 3, t2 = o >= 0 ? o / 3 : -1
        let maxLen = 4 * L / 3 * edgeScale(a, b)
        for pass in 0..<2 {
            for cc in (pass == 0 ? fanA : fanB) {
                let t = Int(cc) / 3
                if t == t1 || t == t2 { continue }
                let v0 = mesh.tris[t * 3], v1 = mesh.tris[t * 3 + 1], v2 = mesh.tris[t * 3 + 2]
                let q0 = (v0 == keep || v0 == remove) ? p : mesh.position(v0)
                let q1 = (v1 == keep || v1 == remove) ? p : mesh.position(v1)
                let q2 = (v2 == keep || v2 == remove) ? p : mesh.position(v2)
                let cr = cross(q1 - q0, q2 - q0)
                let len = length(cr)
                if len < 1e-10 * L * L { return false }
                let d = (cr.x * triNormal[t * 3] + cr.y * triNormal[t * 3 + 1] + cr.z * triNormal[t * 3 + 2]) / len
                if d < 0.2 { return false }
                if v0 != keep && v0 != remove && length(q0 - p) > maxLen { return false }
                if v1 != keep && v1 != remove && length(q1 - p) > maxLen { return false }
                if v2 != keep && v2 != remove && length(q2 - p) > maxLen { return false }
            }
        }
        // apply
        mesh.setPosition(keep, p)
        // the survivor at the midpoint takes the mean size; one that stayed put (a line or fixed end) keeps its own
        if !size.isEmpty && (ca == 0) == (cb == 0) { size[Int(keep)] = 0.5 * (size[Int(a)] + size[Int(b)]) }
        for cc in fanB {
            let t = Int(cc) / 3
            if t == t1 || t == t2 { continue }
            mesh.tris[Int(cc)] = keep
        }
        mesh.tris[t1 * 3] = -1; mesh.tris[t1 * 3 + 1] = -1; mesh.tris[t1 * 3 + 2] = -1
        if t2 >= 0 { mesh.tris[t2 * 3] = -1; mesh.tris[t2 * 3 + 1] = -1; mesh.tris[t2 * 3 + 2] = -1 }
        for cc in fanA { touched[Int(cc) / 3] = true }
        for cc in fanB { touched[Int(cc) / 3] = true }
        return true
    }

    // MARK: flip

    func flipRound() -> Int {
        prepare()
        let n0 = mesh.tris.count
        Remesher.fill(&touched, n0 / 3, false)
        var count = 0
        for c in 0..<n0 where mesh.tris[c] >= 0 {
            let o = Int(mesh.opposite[c])
            if o < 0 || o < c || featureCorner[c] == 1 { continue }
            if touched[c / 3] || touched[o / 3] { continue }
            if tryFlip(c, o) { count += 1 }
        }
        if count > 0 { flips += count; mesh.buildAdjacency() }
        return count
    }

    @inline(__always) func deviation(_ v: Int32, _ val: Int32) -> Int32 {
        let d = val - (boundaryCount[Int(v)] > 0 ? 4 : 6)
        return d * d
    }

    func tryFlip(_ c: Int, _ o: Int) -> Bool {
        let ci = Int32(c)
        let a = mesh.tris[Int(TriMesh.next(ci))], b = mesh.tris[Int(TriMesh.prev(ci))]
        let pc = mesh.tris[c], pd = mesh.tris[o]
        if pc == pd { return false }
        let va = valence[Int(a)], vb = valence[Int(b)], vc = valence[Int(pc)], vd = valence[Int(pd)]
        if va - 1 < 3 || vb - 1 < 3 { return false }
        let before = deviation(a, va) + deviation(b, vb) + deviation(pc, vc) + deviation(pd, vd)
        let after = deviation(a, va - 1) + deviation(b, vb - 1) + deviation(pc, vc + 1) + deviation(pd, vd + 1)
        if after >= before { return false }
        fan(pc, &fanA)
        for cc in fanA where mesh.tris[Int(TriMesh.next(cc))] == pd || mesh.tris[Int(TriMesh.prev(cc))] == pd { return false }
        let t1 = c / 3, t2 = o / 3
        let xa = mesh.position(a), xb = mesh.position(b), xc = mesh.position(pc), xd = mesh.position(pd)
        var avg = SIMD3<Float>(triNormal[t1 * 3] + triNormal[t2 * 3], triNormal[t1 * 3 + 1] + triNormal[t2 * 3 + 1],
                               triNormal[t1 * 3 + 2] + triNormal[t2 * 3 + 2])
        let al = length(avg)
        if al < 1e-6 { return false }
        avg /= al
        let minLen = 1e-4 * L * L
        let n1 = cross(xa - xc, xd - xc), n2 = cross(xd - xc, xb - xc)    // (c,a,d) and (c,d,b)
        let l1 = length(n1), l2 = length(n2)
        if l1 < minLen || l2 < minLen { return false }
        if dot(n1, avg) / l1 < 0.2 || dot(n2, avg) / l2 < 0.2 { return false }
        mesh.tris[t1 * 3] = pc; mesh.tris[t1 * 3 + 1] = a; mesh.tris[t1 * 3 + 2] = pd
        mesh.tris[t2 * 3] = pc; mesh.tris[t2 * 3 + 1] = pd; mesh.tris[t2 * 3 + 2] = b
        valence[Int(a)] -= 1; valence[Int(b)] -= 1; valence[Int(pc)] += 1; valence[Int(pd)] += 1
        touched[t1] = true; touched[t2] = true
        return true
    }

    // MARK: relax

    var sumC = [Float](), sumW = [Float](), sumN = [Float](), newPos = [Float]()

    /// Jacobi tangential relaxation of all vertices at once, then one batched snap onto the reference.
    func relax(reference: SurfaceIndex?) {
        prepare()
        let nv = mesh.vertexCount, nt = mesh.triangleSlots
        Remesher.fill(&sumC, nv * 3, 0)
        Remesher.fill(&sumW, nv, 0)
        Remesher.fill(&sumN, nv * 3, 0)
        for t in 0..<nt where mesh.tris[t * 3] >= 0 {
            let v0 = Int(mesh.tris[t * 3]), v1 = Int(mesh.tris[t * 3 + 1]), v2 = Int(mesh.tris[t * 3 + 2])
            let area = triArea[t]
            let cen = (mesh.position(Int32(v0)) + mesh.position(Int32(v1)) + mesh.position(Int32(v2))) * (area / 3)
            let nx = triNormal[t * 3] * area, ny = triNormal[t * 3 + 1] * area, nz = triNormal[t * 3 + 2] * area
            for k in 0..<3 {
                let v = k == 0 ? v0 : (k == 1 ? v1 : v2)
                sumC[v * 3] += cen.x; sumC[v * 3 + 1] += cen.y; sumC[v * 3 + 2] += cen.z
                sumW[v] += area
                sumN[v * 3] += nx; sumN[v * 3 + 1] += ny; sumN[v * 3 + 2] += nz
            }
        }
        newPos = mesh.positions
        var moved = [Int32]()
        for v in 0..<nv {
            let cls = vClass[v]
            if cls == 3 { continue }
            let p = mesh.position(Int32(v))
            var np = p
            if cls == 0 {
                if sumW[v] <= 0 { continue }
                let q = SIMD3(sumC[v * 3], sumC[v * 3 + 1], sumC[v * 3 + 2]) / sumW[v]
                var d = q - p
                let n = SIMD3(sumN[v * 3], sumN[v * 3 + 1], sumN[v * 3 + 2])
                let nl = length(n)
                if nl > 0 { let u = n / nl; d -= u * dot(d, u) }
                np = p + d
            } else {
                if lineCount[v] != 2 { continue }
                let n0 = mesh.position(lineNbr[v * 2]), n1 = mesh.position(lineNbr[v * 2 + 1])
                let dir = n1 - n0
                let dl = length(dir)
                if dl <= 0 { continue }
                let u = dir / dl
                np = p + u * dot((n0 + n1) * 0.5 - p, u)
            }
            newPos[v * 3] = np.x; newPos[v * 3 + 1] = np.y; newPos[v * 3 + 2] = np.z
            moved.append(Int32(v))
        }
        if let reference, !moved.isEmpty {
            var pts = [Float](repeating: 0, count: moved.count * 3)
            for (i, v) in moved.enumerated() {
                pts[i * 3] = newPos[Int(v) * 3]; pts[i * 3 + 1] = newPos[Int(v) * 3 + 1]; pts[i * 3 + 2] = newPos[Int(v) * 3 + 2]
            }
            let snapped = reference.closestPoints(pts).points
            for (i, v) in moved.enumerated() {
                newPos[Int(v) * 3] = snapped[i * 3]; newPos[Int(v) * 3 + 1] = snapped[i * 3 + 1]
                newPos[Int(v) * 3 + 2] = snapped[i * 3 + 2]
            }
        }
        mesh.positions = newPos
    }
}
