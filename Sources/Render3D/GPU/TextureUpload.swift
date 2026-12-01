import Accelerate
import Foundation
import ImageIO
import Metal

/// Turns a model's encoded images (PNG, JPEG, …) into mipmapped private textures in one batch: ImageIO decodes each
/// into RGBA8 with straight alpha, written straight into one shared staging buffer; one Metal 4 command buffer copies
/// them all into their textures and builds every mip chain on the GPU. Replaces MTKTextureLoader, whose synchronous
/// loads deadlock when several threads load models at once (it waits on internal work that never runs).
enum TextureUpload {
    struct Request {
        var data: Data
        var srgb: Bool
        var name: String
    }

    /// One texture per request, in order. Blocks until the GPU has finished (timeout 30 s).
    static func upload(_ requests: [Request], device: RenderDevice) throws -> [any MTLTexture] {
        guard !requests.isEmpty else { return [] }

        // Pass 1: open every image and lay the staging buffer out (one region per image, 256-byte aligned).
        var images = [CGImage]()
        var offsets = [Int]()
        images.reserveCapacity(requests.count)
        offsets.reserveCapacity(requests.count)
        var total = 0
        for r in requests {
            guard let source = CGImageSourceCreateWithData(r.data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                  image.width > 0, image.height > 0 else {
                throw Render3DError.resource("image \(r.name) can't be decoded")
            }
            images.append(image)
            offsets.append(total)
            total += (image.width * image.height * 4 + 255) & ~255
        }
        guard let staging = device.device.makeBuffer(length: total, options: .storageModeShared) else {
            throw Render3DError.resource("texture staging buffer")
        }

        // Pass 2: decode into the staging buffer (no colour conversion for RGB images, so data maps stay exact).
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var textures = [any MTLTexture]()
        textures.reserveCapacity(requests.count)
        for (i, image) in images.enumerated() {
            let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? sRGB
            guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)) else {
                throw Render3DError.resource("image \(requests[i].name): pixel format")
            }
            var buffer = vImage_Buffer(data: staging.contents().advanced(by: offsets[i]),
                                       height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                                       rowBytes: image.width * 4)
            let err = vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate))
            guard err == kvImageNoError else {
                throw Render3DError.resource("image \(requests[i].name) can't be decoded (vImage \(err))")
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: requests[i].srgb ? .rgba8Unorm_srgb : .rgba8Unorm,
                width: image.width, height: image.height, mipmapped: true)
            desc.usage = .shaderRead
            desc.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: desc) else {
                throw Render3DError.resource("texture for image \(requests[i].name)")
            }
            textures.append(t)
        }

        // One command buffer: every copy, a barrier, then every mip chain.
        guard let allocator = device.device.makeCommandAllocator(),
              let commandBuffer = device.device.makeCommandBuffer(),
              let event = device.device.makeSharedEvent() else {
            throw Render3DError.resource("upload command buffer")
        }
        let residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocation(staging)
        residency.addAllocations(textures)
        residency.commit()

        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("upload encoder")
        }
        for (i, t) in textures.enumerated() {
            encoder.copy(sourceBuffer: staging, sourceOffset: offsets[i], sourceBytesPerRow: t.width * 4,
                         sourceBytesPerImage: t.width * t.height * 4, sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
                         destinationTexture: t, destinationSlice: 0, destinationLevel: 0,
                         destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .blit, visibilityOptions: .device)
        for t in textures where t.mipmapLevelCount > 1 { encoder.generateMipmaps(texture: t) }
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()

        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 30_000) else { throw Render3DError.timeout }
        return textures
    }
}
