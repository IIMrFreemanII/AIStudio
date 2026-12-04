import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures for models that see images: files read by `read_file`, screenshots, recording keyframes.
public enum ImageFiles {
    /// Extensions `read_file` shows as a picture rather than reading as text.
    public static let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"]
    /// The long side a read picture is scaled down to (about what Claude takes before scaling it itself).
    public static let readMaxSide = 1568

    public static func isImage(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// An image file's first frame as a JPEG `data:` URL, with its size in pixels; nil if it can't be decoded.
    public static func load(_ url: URL, maxSide: Int = readMaxSide) -> (dataURL: String, width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let data = jpegDataURL(image, maxSide: maxSide) else { return nil }
        return (data, image.width, image.height)
    }

    /// An image as a JPEG (quality 0.8) `data:` URL, scaled down so its long side is at most `maxSide` pixels.
    public static func jpegDataURL(_ image: CGImage, maxSide: Int) -> String? {
        let k = min(1, Double(maxSide) / Double(max(image.width, image.height, 1)))
        let w = max(1, Int((Double(image.width) * k).rounded())), h = max(1, Int((Double(image.height) * k).rounded()))
        // Redraw opaque: JPEG has no alpha.
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let flat = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, flat, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }
}
