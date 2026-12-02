import Foundation
import Metal
import Testing
import simd
@testable import Render3D

private let denoiserDevice: RenderDevice? = {
    guard let d = RenderDevice.shared, DenoisedUpscaler.isSupported(d) else { return nil }
    return d
}()

/// The MetalFX denoiser stage and its alpha resolve.
struct DenoiserTests {
    // MARK: No GPU

    @Test func inputSizeMaths() {
        func size(_ w: Int, _ h: Int, _ s: Float, _ lo: Float = 1, _ hi: Float = 3) -> [Int] {
            let r = DenoisedUpscaler.inputSize(outputWidth: w, outputHeight: h, scale: s, minScale: lo, maxScale: hi)
            return [r.width, r.height]
        }
        #expect(size(1000, 600, 2) == [500, 300])
        #expect(size(1000, 600, 5) == [333, 200])       // clamped to the maximum 3
        #expect(size(1000, 600, 0.5) == [1000, 600])    // clamped to the minimum 1
        #expect(size(1, 1, 3) == [1, 1])                // never 0
        #expect(size(2, 1, 3) == [1, 1])
    }

    @Test func paramsLayoutIsFixed() {
        #expect(MemoryLayout<DenoiseParamsGPU>.size == 32)
        #expect(MemoryLayout<DenoiseParamsGPU>.stride == 32)
        #expect(MemoryLayout<DenoiseParamsGPU>.offset(of: \.outputSize) == 8)
        #expect(MemoryLayout<DenoiseParamsGPU>.offset(of: \.reset) == 16)
        #expect(MemoryLayout<DenoiseParamsGPU>.offset(of: \.blend) == 20)
    }

    // MARK: GPU

    private static func halton(_ index: Int, _ base: Int) -> Float {
        var f: Float = 1, r: Float = 0, i = index
        while i > 0 {
            f /= Float(base)
            r += f * Float(i % base)
            i /= base
        }
        return r
    }

    private static func texture(_ device: RenderDevice, _ format: MTLPixelFormat, size: Int, usage: MTLTextureUsage,
                                storage: MTLStorageMode = .shared) -> any MTLTexture {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size,
                                                          mipmapped: false)
        td.usage = usage
        td.storageMode = storage
        return device.device.makeTexture(descriptor: td)!
    }

    /// Fills a shared texture with `texels` (one value per pixel, `components` of them).
    private static func fill<T>(_ t: any MTLTexture, components: Int, _ value: (Int, Int) -> [T]) {
        let w = t.width, h = t.height
        var data = [T]()
        data.reserveCapacity(w * h * components)
        for y in 0..<h { for x in 0..<w { data.append(contentsOf: value(x, y)) } }
        data.withUnsafeBytes {
            t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!,
                      bytesPerRow: w * components * MemoryLayout<T>.stride)
        }
    }

    @Test(.enabled(if: denoiserDevice != nil))
    func halfCoveredImageKeepsItsEdgeAndColour() throws {
        let device = try #require(denoiserDevice)
        let n = 128, m = 256
        let usage = DenoisedUpscaler.inputUsage
        let color = Self.texture(device, .rgba16Float, size: n, usage: usage)
        let albedo = Self.texture(device, .rgba8Unorm, size: n, usage: usage)
        let specular = Self.texture(device, .rgba8Unorm, size: n, usage: usage)
        let normal = Self.texture(device, .rgba16Float, size: n, usage: usage)
        let roughness = Self.texture(device, .r16Float, size: n, usage: usage)
        let motion = Self.texture(device, .rg16Float, size: n, usage: usage)
        let depth = Self.texture(device, .depth32Float, size: n, usage: usage, storage: .private)

        let one = Float16(1).bitPattern, zero = Float16(0).bitPattern
        Self.fill(color, components: 4) { x, _ in
            x < n / 2 ? [zero, zero, zero, zero]
                : [Float16(0.5).bitPattern, Float16(0.25).bitPattern, Float16(0.1).bitPattern, one]
        }
        Self.fill(albedo, components: 4) { _, _ in [UInt8(255), 255, 255, 255] }
        Self.fill(specular, components: 4) { _, _ in [UInt8(10), 10, 10, 255] }   // ≈ 0.04
        Self.fill(normal, components: 4) { _, _ in [zero, zero, one, one] }
        Self.fill(roughness, components: 1) { _, _ in [Float16(0.5).bitPattern] }
        Self.fill(motion, components: 2) { _, _ in [zero, zero] }
        let hitDistance = Self.texture(device, .r16Float, size: n, usage: usage)
        Self.fill(hitDistance, components: 1) { _, _ in [zero] }
        let inputs = DenoiserInputs(color: color, depth: depth, diffuseAlbedo: albedo, specularAlbedo: specular,
                                    normal: normal, roughness: roughness, motion: motion,
                                    specularHitDistance: hitDistance)

        let upscaler = try DenoisedUpscaler(device: device, inputWidth: n, inputHeight: n, outputWidth: m,
                                            outputHeight: m)
        let readback = try #require(device.device.makeBuffer(length: m * m * 8, options: .storageModeShared))
        let residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(upscaler.allocations + [color, albedo, specular, normal, roughness, motion, hitDistance, depth,
                                                         readback])
        residency.commit()
        let fence = try #require(device.device.makeFence())
        let event = try #require(device.device.makeSharedEvent())
        let allocator = try #require(device.device.makeCommandAllocator())
        let commandBuffer = try #require(device.device.makeCommandBuffer())

        let pass = MTL4RenderPassDescriptor()
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 0.5
        // A reversed-Z perspective projection (far plane at infinity).
        let f: Float = 1.0 / tan(0.5)
        let near: Float = 0.1
        let projection = simd_float4x4(columns: (SIMD4(f, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, 0, -1),
                                                 SIMD4(0, 0, near, 0)))

        var times = [Double]()
        var eventValue: UInt64 = 0
        for frame in 0..<8 {
            allocator.reset()
            commandBuffer.beginCommandBuffer(allocator: allocator)
            commandBuffer.useResidencySet(residency)
            // The stand-in for the G-buffer pass: clears depth, then signals the fence after its fragment stage.
            let render = try #require(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
            render.updateFence(fence, afterEncoderStages: .fragment)
            render.endEncoding()
            let jitter = SIMD2(Self.halton(frame + 1, 2) - 0.5, Self.halton(frame + 1, 3) - 0.5)
            try upscaler.encode(inputs, frame: DenoiserFrame(jitter: jitter, worldToView: matrix_identity_float4x4,
                                                             viewToClip: projection, resetHistory: frame == 0),
                                slot: frame % 3, fence: fence, into: commandBuffer)
            if frame == 7 {
                let copy = try #require(commandBuffer.makeComputeCommandEncoder())
                copy.barrier(afterQueueStages: .dispatch, beforeStages: .blit, visibilityOptions: .device)
                copy.copy(sourceTexture: upscaler.output, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: m, height: m, depth: 1),
                          destinationBuffer: readback, destinationOffset: 0, destinationBytesPerRow: m * 8,
                          destinationBytesPerImage: m * m * 8)
                copy.endEncoding()
            }
            commandBuffer.endCommandBuffer()

            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var gpuMilliseconds: Double?
            let options = MTL4CommitOptions()
            options.addFeedbackHandler { feedback in
                if feedback.error == nil { gpuMilliseconds = (feedback.gpuEndTime - feedback.gpuStartTime) * 1000 }
                done.signal()
            }
            eventValue += 1
            device.queue.commit([commandBuffer], options: options)
            device.queue.signalEvent(event, value: eventValue)
            #expect(event.wait(untilSignaledValue: eventValue, timeoutMS: 20_000), "frame \(frame) timed out")
            _ = done.wait(timeout: .now() + 5)
            if frame >= 1, let ms = gpuMilliseconds { times.append(ms) }
        }

        let pixels = readback.contents().assumingMemoryBound(to: UInt16.self)
        func texel(_ x: Int, _ y: Int) -> [Float] {
            (0..<4).map { Float(Float16(bitPattern: pixels[(y * m + x) * 4 + $0])) }
        }
        let left = texel(20, 128), right = texel(230, 128)
        #expect(left[3] < 0.05, "alpha at x=20 was \(left[3])")
        #expect(right[3] > 0.95, "alpha at x=230 was \(right[3])")
        for (got, want) in zip(right[0..<3], [Float(0.5), 0.25, 0.1]) {
            #expect(abs(got - want) < 0.05, "right rgb \(right)")
        }
        for c in left[0..<3] { #expect(abs(c) < 0.05, "left rgb \(left)") }

        times.sort()
        let median = times.isEmpty ? Double.nan : times[times.count / 2]
        print(String(format: "[perf] denoiser 128→256: %.2f ms", median))
        #expect(times.isEmpty || median < 50)
    }
}
