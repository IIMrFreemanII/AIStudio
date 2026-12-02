import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// PNG (and any other ImageIO format) to and from `TextureImage`, 8-bit, sRGB bytes as stored (no colour management).
public enum PNGCodec {
    /// 1 channel → gray, 3 → RGB, 4 → RGBA (non-premultiplied), 8 bits per channel. nil when the image is empty or
    /// has a channel count outside 1, 3, 4.
    public static func encode(_ image: TextureImage) -> Data? {
        guard image.width > 0, image.height > 0, [1, 3, 4].contains(image.channels),
              image.pixels.count == image.width * image.height * image.channels else { return nil }
        let space: CGColorSpace
        let info: CGBitmapInfo
        switch image.channels {
        case 1: space = CGColorSpaceCreateDeviceGray(); info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        case 3: space = CGColorSpaceCreateDeviceRGB(); info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        default: space = CGColorSpaceCreateDeviceRGB(); info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        }
        guard let provider = CGDataProvider(data: Data(image.pixels) as CFData),
              let cg = CGImage(width: image.width, height: image.height, bitsPerComponent: 8,
                               bitsPerPixel: 8 * image.channels, bytesPerRow: image.width * image.channels,
                               space: space, bitmapInfo: info, provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Any ImageIO format → exactly `channels` (1, 3 or 4) 8-bit channels. Gray widens by copying, RGB gets alpha 255,
    /// RGBA narrows by dropping alpha, 1 channel from colour takes red.
    public static func decode(_ data: Data, channels: Int) -> TextureImage? {
        guard [1, 3, 4].contains(channels),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0, let native = nativePixels(cg) ?? drawnPixels(cg) else { return nil }
        return convert(native.pixels, width: w, height: h, from: native.channels, to: channels)
    }

    // MARK: private

    /// The image's own bytes when they are plain 8-bit gray, RGB or non-premultiplied RGBA (no copy through a context).
    private static func nativePixels(_ cg: CGImage) -> (pixels: [UInt8], channels: Int)? {
        guard cg.bitsPerComponent == 8, cg.byteOrderInfo == .orderDefault || cg.byteOrderInfo == .orderMask,
              let raw = cg.dataProvider?.data, let base = CFDataGetBytePtr(raw) else { return nil }
        let model = cg.colorSpace?.model
        let alpha = cg.alphaInfo
        let channels: Int
        switch (cg.bitsPerPixel, model, alpha) {
        case (8, .monochrome, .none): channels = 1
        case (24, .rgb, .none): channels = 3
        case (32, .rgb, .noneSkipLast): channels = 3
        case (32, .rgb, .last): channels = 4
        default: return nil
        }
        let step = cg.bitsPerPixel / 8, w = cg.width, h = cg.height, stride = cg.bytesPerRow
        guard CFDataGetLength(raw) >= stride * (h - 1) + w * step else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * channels)
        for y in 0..<h {
            let row = base + y * stride
            for x in 0..<w {
                for c in 0..<channels { out[(y * w + x) * channels + c] = row[x * step + c] }
            }
        }
        return (out, channels)
    }

    /// Fallback: draws into an RGBA context in the image's own colour space (deviceRGB when it isn't RGB), then undoes
    /// the premultiplication.
    private static func drawnPixels(_ cg: CGImage) -> (pixels: [UInt8], channels: Int)? {
        let w = cg.width, h = cg.height
        var space = CGColorSpaceCreateDeviceRGB()
        if let own = cg.colorSpace, own.model == .rgb { space = own }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let ok = out.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        for i in 0..<(w * h) {
            let a = Int(out[i * 4 + 3])
            if a > 0 && a < 255 {
                for c in 0..<3 { out[i * 4 + c] = UInt8(min(255, (Int(out[i * 4 + c]) * 255 + a / 2) / a)) }
            }
        }
        return (out, 4)
    }

    private static func convert(_ p: [UInt8], width: Int, height: Int, from: Int, to: Int) -> TextureImage {
        if from == to { return TextureImage(width: width, height: height, channels: to, pixels: p) }
        var out = [UInt8](repeating: 255, count: width * height * to)
        for i in 0..<(width * height) {
            for c in 0..<to {
                let src: Int
                switch (from, to) {
                case (1, _): src = 0                       // gray widens
                case (_, 1): src = 0                       // colour narrows to red
                default: src = c                           // 3 ↔ 4
                }
                if from == 3 && c == 3 { out[i * to + c] = 255 } else { out[i * to + c] = p[i * from + src] }
            }
        }
        return TextureImage(width: width, height: height, channels: to, pixels: out)
    }
}
