import Foundation

/// Buffers, URIs and accessors: turning the file's bytes into arrays, with every offset checked against its buffer.
extension GLTFConverter {
    // MARK: buffers and URIs

    /// The bytes of buffer `index` (the GLB's BIN chunk, a data: URI or an external file), cached.
    func buffer(_ index: Int) throws -> Data {
        if let cached = bufferCache[index] { return cached }
        guard let list = doc.buffers, list.indices.contains(index) else {
            throw GLTFError.invalid("buffer \(index) doesn't exist")
        }
        let entry = list[index]
        let data: Data
        if let uri = entry.uri {
            data = try loadURI(uri).data
        } else {
            guard index == 0, let bin else {
                throw GLTFError.invalid("buffer \(index) has no uri and there is no GLB binary chunk for it")
            }
            data = bin
        }
        guard let length = entry.byteLength, length >= 0, length <= data.count else {
            throw GLTFError.invalid("buffer \(index) holds \(data.count) bytes, fewer than its byteLength")
        }
        bufferCache[index] = data
        return data
    }

    /// Reads a data: URI, or an external file next to the base URL (percent-decoded).
    func loadURI(_ uri: String) throws -> (data: Data, mimeType: String?) {
        if uri.hasPrefix("data:") {
            guard let comma = uri.firstIndex(of: ",") else { throw GLTFError.invalid("a data: URI has no comma") }
            let header = String(uri[uri.index(uri.startIndex, offsetBy: 5)..<comma])
            let payload = String(uri[uri.index(after: comma)...])
            let mime = header.split(separator: ";", omittingEmptySubsequences: false).first.map(String.init)
            let mimeType = (mime?.isEmpty ?? true) ? nil : mime
            if header.hasSuffix(";base64") {
                guard let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]) else {
                    throw GLTFError.invalid("a data: URI isn't valid base64")
                }
                return (data, mimeType)
            }
            return (Data((payload.removingPercentEncoding ?? payload).utf8), mimeType)
        }
        // Remote files aren't fetched.
        if uri.contains("://") { throw GLTFError.missingFile(uri) }
        guard let baseURL else { throw GLTFError.missingFile(uri) }
        let path = uri.removingPercentEncoding ?? uri
        do {
            return (try Data(contentsOf: baseURL.appendingPathComponent(path)), nil)
        } catch {
            throw GLTFError.missingFile(path)
        }
    }

    /// The bytes of a whole bufferView (used for embedded images).
    func bufferViewBytes(_ index: Int) throws -> Data {
        let view = try bufferView(index)
        let data = try buffer(view.buffer)
        return data.subdata(in: (data.startIndex + view.offset)..<(data.startIndex + view.offset + view.length))
    }

    // MARK: bufferViews

    struct ViewInfo {
        var buffer: Int
        var offset: Int
        var length: Int
        var stride: Int?
    }

    /// bufferView `index` with its offsets checked to lie inside its buffer.
    func bufferView(_ index: Int) throws -> ViewInfo {
        guard let list = doc.bufferViews, list.indices.contains(index) else {
            throw GLTFError.invalid("bufferView \(index) doesn't exist")
        }
        let v = list[index]
        guard let b = v.buffer, let length = v.byteLength else {
            throw GLTFError.invalid("bufferView \(index) is missing its buffer or byteLength")
        }
        let offset = v.byteOffset ?? 0
        guard offset >= 0, length >= 0, offset <= Self.sizeLimit, length <= Self.sizeLimit else {
            throw GLTFError.invalid("bufferView \(index) has a negative or absurd offset or length")
        }
        let data = try buffer(b)
        guard offset + length <= data.count else {
            throw GLTFError.invalid("bufferView \(index) reaches past the end of buffer \(b)")
        }
        if let s = v.byteStride, s < 4 || s > 252 {
            throw GLTFError.invalid("bufferView \(index) has byteStride \(s), outside 4...252")
        }
        return ViewInfo(buffer: b, offset: offset, length: length, stride: v.byteStride)
    }

    static let sizeLimit = 1 << 40
    /// Most elements one accessor may hold (stops a bogus count from allocating gigabytes).
    static let elementLimit = 1 << 28

    /// Where `count` elements of `elementSize` bytes start inside bufferView `viewIndex`, checked to fit.
    func region(view viewIndex: Int, byteOffset: Int, count: Int, elementSize: Int, useViewStride: Bool,
                what: String) throws -> (data: Data, start: Int, stride: Int) {
        let view = try bufferView(viewIndex)
        let stride = useViewStride ? (view.stride ?? elementSize) : elementSize
        guard stride >= elementSize else {
            throw GLTFError.invalid("\(what) has elements of \(elementSize) bytes but its bufferView stride is \(stride)")
        }
        guard byteOffset >= 0, byteOffset <= Self.sizeLimit else {
            throw GLTFError.invalid("\(what) has a negative byteOffset")
        }
        let needed = count == 0 ? 0 : (count - 1) * stride + elementSize
        guard byteOffset + needed <= view.length else {
            throw GLTFError.invalid("\(what) reads past the end of bufferView \(viewIndex)")
        }
        return (try buffer(view.buffer), view.offset + byteOffset, stride)
    }

    // MARK: accessors

    static func componentSize(_ type: Int) -> Int? {
        switch type {
        case 5120, 5121: return 1
        case 5122, 5123: return 2
        case 5125, 5126: return 4
        default: return nil
        }
    }

    static func componentCount(_ type: String) -> Int? {
        switch type {
        case "SCALAR": return 1
        case "VEC2": return 2
        case "VEC3": return 3
        case "VEC4": return 4
        default: return nil
        }
    }

    /// Reads accessor `index` as flat components (`count × components` values) with `load` converting each one.
    /// `allowed` lists the accessor types the caller accepts. Handles byteStride, a missing bufferView (zeros) and sparse.
    func readAccessor<T: Numeric>(_ index: Int, allowed: [String], what: String,
                                  load: (UnsafeRawBufferPointer, Int, Int, Bool) -> T) throws -> (values: [T], comps: Int) {
        guard let list = doc.accessors, list.indices.contains(index) else {
            throw GLTFError.invalid("accessor \(index) (\(what)) doesn't exist")
        }
        let acc = list[index]
        let name = "accessor \(index) (\(what))"
        guard let type = acc.type, allowed.contains(type), let comps = Self.componentCount(type) else {
            throw GLTFError.invalid("\(name) has type \(acc.type ?? "none"), expected \(allowed.joined(separator: " or "))")
        }
        guard let ct = acc.componentType, let csize = Self.componentSize(ct) else {
            throw GLTFError.invalid("\(name) has an unknown componentType")
        }
        guard let count = acc.count, count >= 0, count <= Self.elementLimit else {
            throw GLTFError.invalid("\(name) has a missing, negative or huge count")
        }
        let normalized = acc.normalized ?? false
        let elementSize = comps * csize
        var out = [T](repeating: .zero, count: count * comps)

        if let viewIndex = acc.bufferView {
            let r = try region(view: viewIndex, byteOffset: acc.byteOffset ?? 0, count: count, elementSize: elementSize,
                               useViewStride: true, what: name)
            r.data.withUnsafeBytes { p in
                for e in 0..<count {
                    let base = r.start + e * r.stride
                    for c in 0..<comps { out[e * comps + c] = load(p, base + c * csize, ct, normalized) }
                }
            }
        }

        if let sparse = acc.sparse {
            guard let sCount = sparse.count, sCount >= 0, sCount <= count,
                  let si = sparse.indices, let sv = sparse.values,
                  let siView = si.bufferView, let svView = sv.bufferView,
                  let sct = si.componentType, [5121, 5123, 5125].contains(sct),
                  let sSize = Self.componentSize(sct) else {
                throw GLTFError.invalid("\(name) has a malformed sparse block")
            }
            let ir = try region(view: siView, byteOffset: si.byteOffset ?? 0, count: sCount, elementSize: sSize,
                                useViewStride: false, what: "\(name) sparse indices")
            let vr = try region(view: svView, byteOffset: sv.byteOffset ?? 0, count: sCount, elementSize: elementSize,
                                useViewStride: false, what: "\(name) sparse values")
            var bad = false
            ir.data.withUnsafeBytes { ip in
                vr.data.withUnsafeBytes { vp in
                    for k in 0..<sCount {
                        let target = Int(Self.loadUInt(ip, ir.start + k * sSize, sct, false))
                        guard target < count else { bad = true; return }
                        for c in 0..<comps {
                            out[target * comps + c] = load(vp, vr.start + k * elementSize + c * csize, ct, normalized)
                        }
                    }
                }
            }
            if bad { throw GLTFError.invalid("\(name) has a sparse index past its count") }
        }
        return (out, comps)
    }

    /// Floats from an accessor of any component type (`normalized` converts per the glTF spec).
    func floats(_ index: Int, allowed: [String], what: String) throws -> (values: [Float], comps: Int) {
        try readAccessor(index, allowed: allowed, what: what) { p, o, ct, normalized in
            Self.loadFloat(p, o, ct, normalized)
        }
    }

    /// Unsigned indices from a SCALAR accessor of UInt8, UInt16 or UInt32.
    func indices(_ index: Int) throws -> [UInt32] {
        if let list = doc.accessors, list.indices.contains(index),
           let ct = list[index].componentType, ![5121, 5123, 5125].contains(ct) {
            throw GLTFError.invalid("the index accessor \(index) must be UInt8, UInt16 or UInt32")
        }
        return try readAccessor(index, allowed: ["SCALAR"], what: "indices") { p, o, ct, _ in
            Self.loadUInt(p, o, ct, false)
        }.values
    }

    static func loadFloat(_ p: UnsafeRawBufferPointer, _ o: Int, _ ct: Int, _ normalized: Bool) -> Float {
        switch ct {
        case 5126:
            return Float(bitPattern: UInt32(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt32.self)))
        case 5120:
            let c = Float(p.loadUnaligned(fromByteOffset: o, as: Int8.self))
            return normalized ? max(c / 127, -1) : c
        case 5121:
            let c = Float(p.loadUnaligned(fromByteOffset: o, as: UInt8.self))
            return normalized ? c / 255 : c
        case 5122:
            let c = Float(Int16(littleEndian: p.loadUnaligned(fromByteOffset: o, as: Int16.self)))
            return normalized ? max(c / 32767, -1) : c
        case 5123:
            let c = Float(UInt16(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt16.self)))
            return normalized ? c / 65535 : c
        default:
            let c = Double(UInt32(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt32.self)))
            return Float(normalized ? c / Double(UInt32.max) : c)
        }
    }

    static func loadUInt(_ p: UnsafeRawBufferPointer, _ o: Int, _ ct: Int, _ normalized: Bool) -> UInt32 {
        switch ct {
        case 5121: return UInt32(p.loadUnaligned(fromByteOffset: o, as: UInt8.self))
        case 5123: return UInt32(UInt16(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt16.self)))
        default: return UInt32(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt32.self))
        }
    }
}
