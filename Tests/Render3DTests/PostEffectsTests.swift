import Foundation
import Metal
import Testing
import simd
@testable import Render3D

/// Depth of field, bloom and vignette (the post stage).
struct PostEffectsTests {
    // MARK: Helpers

    private static func makeTexture(_ device: RenderDevice, size: Int, format: MTLPixelFormat = .rgba16Float,
                                    storage: MTLStorageMode = .shared) -> any MTLTexture {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size,
                                                          mipmapped: false)
        td.usage = [.shaderRead, .shaderWrite]
        td.storageMode = storage
        return device.device.makeTexture(descriptor: td)!
    }

    /// A shared rgba16Float image filled from `pixel(x, y) -> (r, g, b, a)`.
    private static func hdrImage(_ device: RenderDevice, size: Int,
                                 _ pixel: (Int, Int) -> SIMD4<Float>) -> any MTLTexture {
        let t = makeTexture(device, size: size)
        var data = [UInt16]()
        data.reserveCapacity(size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let p = pixel(x, y)
                for c in 0..<4 { data.append(Float16(p[c]).bitPattern) }
            }
        }
        data.withUnsafeBytes {
            t.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: $0.baseAddress!,
                      bytesPerRow: size * 8)
        }
        return t
    }

    /// A private depth32Float image filled from `value(x, y)` by blitting from a shared buffer.
    private static func depthImage(_ device: RenderDevice, size: Int, _ value: (Int, Int) -> Float) throws
        -> any MTLTexture {
        let t = makeTexture(device, size: size, format: .depth32Float, storage: .private)
        var data = [Float]()
        data.reserveCapacity(size * size)
        for y in 0..<size { for x in 0..<size { data.append(value(x, y)) } }
        let buffer = try #require(data.withUnsafeBytes {
            device.device.makeBuffer(bytes: $0.baseAddress!, length: size * size * 4, options: .storageModeShared)
        })
        let queue = try #require(device.device.makeCommandQueue())
        let cb = try #require(queue.makeCommandBuffer())
        let blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: size * 4, sourceBytesPerImage: size * size * 4,
                  sourceSize: MTLSize(width: size, height: size, depth: 1), to: t, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return t
    }

    /// Reversed-Z depth of a point `distance` away for a camera with the given near and far planes.
    private static func depth(distance: Float, near: Float = 0.1, far: Float = 100) -> Float {
        let x = near / (far - near), y = far * near / (far - near)
        return y / distance - x
    }

    private static let frame: PostFrame = {
        let n: Float = 0.1, f: Float = 100
        return PostFrame(depthToDistance: SIMD2(n / (f - n), f * n / (f - n)), focusDistance: 2)
    }()

    private final class Run {
        let device: RenderDevice
        let processor: PostProcessor
        let hdr: any MTLTexture, depth: any MTLTexture
        let readback: any MTLBuffer
        let residency: any MTLResidencySet
        let event: any MTLSharedEvent
        let allocator: any MTL4CommandAllocator
        let commandBuffer: any MTL4CommandBuffer
        let size: Int
        var eventValue: UInt64 = 0

        init(_ device: RenderDevice, size: Int, hdr: any MTLTexture, depth: any MTLTexture) throws {
            self.device = device
            self.size = size
            self.hdr = hdr
            self.depth = depth
            processor = try PostProcessor(device: device, width: size, height: size)
            readback = try #require(device.device.makeBuffer(length: size * size * 8, options: .storageModeShared))
            residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            residency.addAllocations(processor.allocations + [hdr, depth, readback])
            residency.commit()
            event = try #require(device.device.makeSharedEvent())
            allocator = try #require(device.device.makeCommandAllocator())
            commandBuffer = try #require(device.device.makeCommandBuffer())
        }

        /// Encodes one frame, optionally copies the result to `readback`, waits; returns the wall clock in ms.
        @discardableResult
        func go(_ settings: PostEffects, readBack: Bool, slot: Int = 0, output: Int = 0) throws -> Double {
            let start = DispatchTime.now()
            allocator.reset()
            commandBuffer.beginCommandBuffer(allocator: allocator)
            commandBuffer.useResidencySet(residency)
            let result = try processor.encode(hdr: hdr, depth: depth, settings: settings, frame: PostEffectsTests.frame,
                                              output: output, slot: slot, fence: nil, into: commandBuffer)
            if readBack {
                let copy = try #require(commandBuffer.makeComputeCommandEncoder())
                copy.barrier(afterQueueStages: .dispatch, beforeStages: .blit, visibilityOptions: .device)
                copy.copy(sourceTexture: result, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: size, height: size, depth: 1),
                          destinationBuffer: readback, destinationOffset: 0, destinationBytesPerRow: size * 8,
                          destinationBytesPerImage: size * size * 8)
                copy.endEncoding()
            }
            commandBuffer.endCommandBuffer()
            eventValue += 1
            device.queue.commit([commandBuffer])
            device.queue.signalEvent(event, value: eventValue)
            #expect(event.wait(untilSignaledValue: eventValue, timeoutMS: 20_000), "post encode timed out")
            return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        }

        func texel(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let p = readback.contents().assumingMemoryBound(to: UInt16.self)
            return SIMD4((0..<4).map { Float(Float16(bitPattern: p[(y * size + x) * 4 + $0])) })
        }
    }

    // MARK: No GPU

    @Test func paramsLayoutIsFixed() {
        #expect(MemoryLayout<PostParamsGPU>.size == 64)
        #expect(MemoryLayout<PostParamsGPU>.stride == 64)
    }

    // MARK: GPU

    @Test(.enabled(if: RenderDevice.shared != nil))
    func nothingEnabledReturnsTheInput() throws {
        let device = try #require(RenderDevice.shared)
        let n = 64
        let hdr = Self.hdrImage(device, size: n) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        let depth = try Self.depthImage(device, size: n) { _, _ in 0.5 }
        let post = try PostProcessor(device: device, width: n, height: n)
        let cb = try #require(device.device.makeCommandBuffer())
        let allocator = try #require(device.device.makeCommandAllocator())
        cb.beginCommandBuffer(allocator: allocator)
        let out = try post.encode(hdr: hdr, depth: depth, settings: PostEffects(), frame: Self.frame, output: 0,
                                  slot: 0, fence: nil, into: cb)
        cb.endCommandBuffer()
        #expect(out === hdr)
    }

    @Test(.enabled(if: RenderDevice.shared != nil))
    func vignetteDarkensTheCorners() throws {
        let device = try #require(RenderDevice.shared)
        let n = 256
        let hdr = Self.hdrImage(device, size: n) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        let depth = try Self.depthImage(device, size: n) { _, _ in 0.5 }
        let run = try Run(device, size: n, hdr: hdr, depth: depth)
        var settings = PostEffects()
        settings.vignette = .init(enabled: true, intensity: 0.35, smoothness: 0.5)
        try run.go(settings, readBack: true)
        #expect(abs(run.texel(n / 2, n / 2).x - 0.5) < 0.01)
        #expect(abs(run.texel(0, 0).x - 0.5 * 0.65) < 0.02, "corner \(run.texel(0, 0))")
        for (x, y) in [(0, 0), (n - 1, 0), (n / 2, n / 2), (10, 200), (n - 1, n - 1)] {
            #expect(run.texel(x, y).w == 1)
        }
    }

    @Test(.enabled(if: RenderDevice.shared != nil))
    func bloomSpreadsLightAndKeepsEnergy() throws {
        let device = try #require(RenderDevice.shared)
        let n = 256
        func inSquare(_ x: Int, _ y: Int) -> Bool { x >= n / 2 - 4 && x < n / 2 + 4 && y >= n / 2 - 4 && y < n / 2 + 4 }
        let depth = try Self.depthImage(device, size: n) { _, _ in 0.5 }
        var settings = PostEffects()
        settings.bloom = .init(enabled: true, intensity: 0.2, radius: 1)

        let opaque = Self.hdrImage(device, size: n) { x, y in inSquare(x, y) ? SIMD4(50, 50, 50, 1) : SIMD4(0, 0, 0, 1) }
        let run = try Run(device, size: n, hdr: opaque, depth: depth)
        try run.go(settings, readBack: true)
        #expect(run.texel(n / 2 + 4 + 24, n / 2).x > 0.01, "24 px away \(run.texel(n / 2 + 28, n / 2))")
        var sumIn: Double = 0, sumOut: Double = 0
        for y in 0..<n {
            for x in 0..<n {
                sumIn += inSquare(x, y) ? 150 : 0
                let t = run.texel(x, y)
                sumOut += Double(t.x + t.y + t.z)
            }
        }
        #expect(abs(sumOut - sumIn) < 0.2 * sumIn, "energy in \(sumIn) out \(sumOut)")

        let clear = Self.hdrImage(device, size: n) { x, y in inSquare(x, y) ? SIMD4(50, 50, 50, 1) : SIMD4(0, 0, 0, 0) }
        let run2 = try Run(device, size: n, hdr: clear, depth: depth)
        try run2.go(settings, readBack: true)
        #expect(run2.texel(n / 2 + 6, n / 2).w > 0, "next to the square \(run2.texel(n / 2 + 6, n / 2))")
        #expect(run2.texel(n - 1, n - 1).w < 0.01, "far corner \(run2.texel(n - 1, n - 1))")
    }

    @Test(.enabled(if: RenderDevice.shared != nil))
    func depthOfFieldBlursOnlyTheFarHalf() throws {
        let device = try #require(RenderDevice.shared)
        let n = 256
        let hdr = Self.hdrImage(device, size: n) { x, _ in
            let v: Float = (x / 2) % 2 == 0 ? 0 : 1
            return SIMD4(v, v, v, 1)
        }
        let near = Self.depth(distance: 2), far = Self.depth(distance: 50)
        let depth = try Self.depthImage(device, size: n) { x, _ in x < n / 2 ? near : far }
        let run = try Run(device, size: n, hdr: hdr, depth: depth)
        var settings = PostEffects()
        settings.depthOfField = .init(enabled: true, focusDistance: 2, aperture: 1, maxBlur: 0.05)
        try run.go(settings, readBack: true)
        func contrast(_ xs: Range<Int>) -> Float {
            var s: Float = 0, c: Float = 0
            for y in stride(from: 20, to: n - 20, by: 7) {
                for x in xs { s += abs(run.texel(x, y).x - 0.5); c += 1 }
            }
            return s / c
        }
        let left = contrast(20..<(n / 2 - 20)), right = contrast((n / 2 + 20)..<(n - 20))
        #expect(left > 0.4, "left contrast \(left)")
        #expect(right < 0.15, "right contrast \(right)")
    }

    @Test(.enabled(if: RenderDevice.shared != nil))
    func timing() throws {
        let device = try #require(RenderDevice.shared)
        let n = 1024
        let hdr = Self.hdrImage(device, size: n) { x, y in
            let v = Float((x ^ y) & 31) / 8
            return SIMD4(v, v, v, 1)
        }
        let depth = try Self.depthImage(device, size: n) { x, _ in Self.depth(distance: 1 + Float(x) / 100) }
        let run = try Run(device, size: n, hdr: hdr, depth: depth)
        var settings = PostEffects()
        settings.depthOfField = .init(enabled: true, focusDistance: 3, aperture: 0.5, maxBlur: 0.02)
        settings.bloom = .init(enabled: true, intensity: 0.1, radius: 1)
        settings.vignette = .init(enabled: true, intensity: 0.35, smoothness: 0.5)
        try run.go(settings, readBack: false)
        var times = [Double]()
        for i in 0..<10 { times.append(try run.go(settings, readBack: false, slot: i % 3, output: i % 2)) }
        times.sort()
        let median = times[times.count / 2]
        print(String(format: "[perf] post effects 1024x1024 (dof + bloom + vignette): %.2f ms", median))
        #expect(median < 100)
    }
}
