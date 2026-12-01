import Foundation

/// A decoded HDR image: linear RGB as half floats, 4 per pixel (alpha 1), rows top to bottom.
public struct HDRImage: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var pixels: [Float16]

    public init(width: Int, height: Int, pixels: [Float16]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

public enum HDRDecoder {
    /// Radiance RGBE (.hdr, "#?RADIANCE"/"#?RGBE", FORMAT=32-bit_rle_rgbe, "-Y h +X w" orientation): both the
    /// new-style run-length scanlines and flat/uncompressed ones. Throws `Render3DError.resource` with a clear message.
    public static func decode(_ data: Data) throws -> HDRImage {
        try data.withUnsafeBytes { raw in
            try decode(raw.bindMemory(to: UInt8.self))
        }
    }

    /// RGBE exponent byte → the factor for `(c + 0.5)`: 2^(e − 136), so `(c + 0.5)/256 · 2^(e − 128)`; 0 for e == 0.
    private static let scaleTable: [Float] = (0..<256).map { e in e == 0 ? 0 : Float(sign: .plus, exponent: e - 136, significand: 1) }

    private static func fail(_ why: String) -> Render3DError { .resource("HDR file: \(why)") }

    private static func decode(_ bytes: UnsafeBufferPointer<UInt8>) throws -> HDRImage {
        let count = bytes.count
        var pos = 0

        // Header: text lines up to the first empty line, then the resolution line.
        func readLine() -> String? {
            guard pos < count else { return nil }
            let start = pos
            while pos < count && bytes[pos] != 0x0A { pos += 1 }
            let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<pos]), as: UTF8.self)
            pos += 1   // the newline
            return line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        guard let magic = readLine(), magic == "#?RADIANCE" || magic == "#?RGBE" else {
            throw fail("not a Radiance file (the first line must be #?RADIANCE or #?RGBE)")
        }
        var sawBlank = false
        while let line = readLine() {
            if line.isEmpty { sawBlank = true; break }
            if line.hasPrefix("FORMAT="), line != "FORMAT=32-bit_rle_rgbe" {
                throw fail("unsupported \(line) (only 32-bit_rle_rgbe)")
            }
        }
        guard sawBlank, let resolution = readLine() else { throw fail("the header ends too early") }
        let parts = resolution.split(separator: " ")
        guard parts.count == 4, parts[0] == "-Y", parts[2] == "+X", let height = Int(parts[1]),
              let width = Int(parts[3]) else {
            throw fail("unsupported orientation \"\(resolution)\" (only -Y h +X w)")
        }
        guard width > 0, height > 0, width <= 1 << 15, height <= 1 << 15 else {
            throw fail("bad size \(width)x\(height)")
        }

        let scales = scaleTable
        var scan = [UInt8](repeating: 0, count: width * 4)   // one scanline, RGBE per pixel
        var failure: Render3DError?
        let pixels = [Float16](unsafeUninitializedCapacity: width * height * 4) { out, initialized in
            initialized = 0
            scales.withUnsafeBufferPointer { scale in
                scan.withUnsafeMutableBufferPointer { line in
                    for y in 0..<height {
                        guard readScanline(bytes, &pos, line, width) else {
                            failure = fail("the pixel data ends early (scanline \(y) of \(height))")
                            return
                        }
                        var o = y * width * 4
                        for x in 0..<width {
                            let e = Int(line[x * 4 + 3])
                            let f = scale[e]
                            out[o] = Float16(min((Float(line[x * 4]) + 0.5) * f, 65504))
                            out[o + 1] = Float16(min((Float(line[x * 4 + 1]) + 0.5) * f, 65504))
                            out[o + 2] = Float16(min((Float(line[x * 4 + 2]) + 0.5) * f, 65504))
                            out[o + 3] = 1
                            o += 4
                        }
                    }
                }
            }
            initialized = width * height * 4
        }
        if let failure { throw failure }
        return HDRImage(width: width, height: height, pixels: pixels)
    }

    /// Reads one scanline into `line` as RGBE per pixel. New-style RLE (2, 2, hi, lo, then four run-length coded
    /// channels) or flat; false when the data runs out or is corrupt.
    private static func readScanline(_ bytes: UnsafeBufferPointer<UInt8>, _ pos: inout Int,
                                     _ line: UnsafeMutableBufferPointer<UInt8>, _ width: Int) -> Bool {
        let count = bytes.count
        let rle = width >= 8 && width <= 0x7FFF && pos + 4 <= count && bytes[pos] == 2 && bytes[pos + 1] == 2
            && bytes[pos + 2] & 0x80 == 0
        if !rle {
            guard pos + width * 4 <= count else { return false }
            for i in 0..<width * 4 { line[i] = bytes[pos + i] }
            pos += width * 4
            return true
        }
        guard Int(bytes[pos + 2]) << 8 | Int(bytes[pos + 3]) == width else { return false }
        pos += 4
        for channel in 0..<4 {
            var x = 0
            while x < width {
                guard pos < count else { return false }
                var run = Int(bytes[pos])
                pos += 1
                if run > 128 {
                    run -= 128
                    guard run <= width - x, pos < count else { return false }
                    let v = bytes[pos]
                    pos += 1
                    for _ in 0..<run { line[x * 4 + channel] = v; x += 1 }
                } else {
                    guard run > 0, run <= width - x, pos + run <= count else { return false }
                    for _ in 0..<run { line[x * 4 + channel] = bytes[pos]; pos += 1; x += 1 }
                }
            }
        }
        return true
    }
}
