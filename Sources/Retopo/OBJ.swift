import Foundation

/// Minimal Wavefront OBJ reader and writer (vertices and faces only).
public enum OBJ {
    public static func read(_ url: URL) throws -> PolyMesh {
        let data = try Data(contentsOf: url)
        return try data.withUnsafeBytes { raw -> PolyMesh in
            try parse(raw.bindMemory(to: UInt8.self))
        }
    }

    static func parse(_ text: String) throws -> PolyMesh {
        try Array(text.utf8).withUnsafeBufferPointer { try parse($0) }
    }

    static func parse(_ b: UnsafeBufferPointer<UInt8>) throws -> PolyMesh {
        var mesh = PolyMesh()
        mesh.positions.reserveCapacity(b.count / 4)
        mesh.faceVerts.reserveCapacity(b.count / 4)
        let n = b.count
        var i = 0
        var line = 0
        @inline(__always) func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 13 }

        func parseFloat(_ i: inout Int, _ end: Int) throws -> Float {
            while i < end && isSpace(b[i]) { i += 1 }
            let s = i
            var neg = false
            if i < end && (b[i] == 45 || b[i] == 43) { neg = b[i] == 45; i += 1 }
            var mant: UInt64 = 0
            var digits = 0, scale = 0
            while i < end, b[i] >= 48, b[i] <= 57 {
                if digits < 18 { mant = mant * 10 + UInt64(b[i] - 48); digits += 1 } else { scale += 1 }
                i += 1
            }
            if i < end && b[i] == 46 {
                i += 1
                while i < end, b[i] >= 48, b[i] <= 57 {
                    if digits < 18 { mant = mant * 10 + UInt64(b[i] - 48); digits += 1; scale -= 1 }
                    i += 1
                }
            }
            if i == s || (digits == 0) { throw RetopoError.parse("line \(line): bad number") }
            var exp = 0
            if i < end && (b[i] == 101 || b[i] == 69) {
                i += 1
                var eneg = false
                if i < end && (b[i] == 45 || b[i] == 43) { eneg = b[i] == 45; i += 1 }
                var ed = 0
                while i < end, b[i] >= 48, b[i] <= 57 { exp = exp * 10 + Int(b[i] - 48); ed += 1; i += 1 }
                if ed == 0 { throw RetopoError.parse("line \(line): bad exponent") }
                if eneg { exp = -exp }
            }
            if i < end && !isSpace(b[i]) { throw RetopoError.parse("line \(line): bad number") }
            let e10 = exp + scale
            var v = Double(mant)
            if e10 != 0 { v *= pow(10.0, Double(e10)) }
            return Float(neg ? -v : v)
        }

        while i < n {
            line += 1
            var end = i
            while end < n && b[end] != 10 { end += 1 }
            var j = i
            while j < end && isSpace(b[j]) { j += 1 }
            if j < end {
                if b[j] == 118 && j + 1 < end && isSpace(b[j + 1]) {          // "v "
                    j += 1
                    let x = try parseFloat(&j, end)
                    let y = try parseFloat(&j, end)
                    let z = try parseFloat(&j, end)
                    mesh.positions.append(x); mesh.positions.append(y); mesh.positions.append(z)
                } else if b[j] == 102 && j + 1 < end && isSpace(b[j + 1]) {   // "f "
                    j += 1
                    let vc = Int32(mesh.positions.count / 3)
                    var count = 0
                    while true {
                        while j < end && isSpace(b[j]) { j += 1 }
                        if j >= end { break }
                        var neg = false
                        if b[j] == 45 { neg = true; j += 1 }
                        var idx = 0, d = 0
                        while j < end, b[j] >= 48, b[j] <= 57 { idx = idx * 10 + Int(b[j] - 48); d += 1; j += 1 }
                        if d == 0 { throw RetopoError.parse("line \(line): bad face index") }
                        // skip /t and /n parts
                        while j < end && !isSpace(b[j]) {
                            if b[j] != 47 && !(b[j] >= 48 && b[j] <= 57) && b[j] != 45 {
                                throw RetopoError.parse("line \(line): bad face token")
                            }
                            j += 1
                        }
                        let v: Int32
                        if neg { v = vc - Int32(idx) } else { v = Int32(idx) - 1 }
                        if idx == 0 || v < 0 || v >= vc { throw RetopoError.parse("line \(line): face index out of range") }
                        mesh.faceVerts.append(v)
                        count += 1
                    }
                    if count < 3 { throw RetopoError.parse("line \(line): face with fewer than 3 vertices") }
                    mesh.faceStart.append(Int32(mesh.faceVerts.count))
                }
            }
            i = end + 1
        }
        return mesh
    }

    public static func write(_ mesh: PolyMesh, to url: URL) throws {
        var out = [UInt8]()
        out.reserveCapacity(mesh.vertexCount * 32 + mesh.faceVerts.count * 8)
        for v in 0..<mesh.vertexCount {
            let s = String(format: "v %.7f %.7f %.7f\n", mesh.positions[v * 3], mesh.positions[v * 3 + 1], mesh.positions[v * 3 + 2])
            out.append(contentsOf: s.utf8)
        }
        for f in 0..<mesh.faceCount {
            out.append(102)
            for i in Int(mesh.faceStart[f])..<Int(mesh.faceStart[f + 1]) {
                out.append(32)
                out.append(contentsOf: String(Int(mesh.faceVerts[i]) + 1).utf8)
            }
            out.append(10)
        }
        try Data(out).write(to: url, options: .atomic)
    }
}
