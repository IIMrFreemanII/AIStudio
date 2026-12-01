import CoreGraphics
import ImageIO
import Foundation

/// A linear HDR image read back from the renderer: RGBA half floats (IEEE 754 binary16 bit patterns, so it builds
/// without `Float16`), premultiplied alpha, linear Rec. 709 primaries, rows top to bottom.
public struct LinearImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// width × height × 4 values.
    public let pixels: [UInt16]

    public init(width: Int, height: Int, pixels: [UInt16]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// A 16-bit float CGImage in extended linear sRGB (premultiplied last), or nil.
    public func cgImage() -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let provider = CGDataProvider(data: pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData) else {
            return nil
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue
                                | CGImageAlphaInfo.premultipliedLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: width * 8, space: space, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Writes an OpenEXR file (ImageIO, "com.ilm.openexr-image").
    public func writeEXR(to url: URL) throws {
        guard let image = cgImage() else { throw Render3DError.resource("EXR image data") }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "com.ilm.openexr-image" as CFString,
                                                                1, nil) else {
            throw Render3DError.resource("EXR destination \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Render3DError.resource("EXR write \(url.lastPathComponent)")
        }
    }
}
