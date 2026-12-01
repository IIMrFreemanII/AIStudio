import CoreGraphics
import Foundation
import Metal
import simd

/// One image to render: a camera, a size and a background.
public struct OffscreenView: Sendable, Equatable {
    public var camera: Camera3D
    public var width: Int
    public var height: Int
    /// nil is transparent; otherwise linear rgba (premultiplied into the clear colour).
    public var background: SIMD4<Float>?

    public init(camera: Camera3D, width: Int, height: Int, background: SIMD4<Float>? = nil) {
        self.camera = camera
        self.width = width
        self.height = height
        self.background = background
    }
}

/// Renders a model to images without a window (agent pictures, thumbnails, tests). Safe to call from any thread;
/// renders are serialized. Render targets and the per-view uniform buffer are cached and reused between calls.
public final class OffscreenRenderer: @unchecked Sendable {
    private let device: RenderDevice
    private let lock = NSLock()
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let argumentTable: any MTL4ArgumentTable
    private let event: any MTLSharedEvent
    private var eventValue: UInt64 = 0
    private let depthWrite: any MTLDepthStencilState
    private let depthReadOnly: any MTLDepthStencilState
    private var pipelines: [PipelineKey: any MTLRenderPipelineState] = [:]

    private struct PipelineKey: Hashable { var sampleCount: Int; var blending: Bool }

    /// MSAA colour (or the resolve texture itself when single sample), MSAA depth, and the shared resolve texture.
    private struct Targets {
        var color: any MTLTexture
        var depth: any MTLTexture
        var resolve: any MTLTexture
        var lastUsed: UInt64
    }
    private struct TargetKey: Hashable { var width: Int, height: Int, samples: Int, slot: Int }

    private var targets: [TargetKey: Targets] = [:]
    private var tick: UInt64 = 0
    private static let maxCachedTargets = 8

    /// One slot of per-view uniforms, rounded up so each slot's address is 256-byte aligned.
    private static let uniformSlot = (MemoryLayout<FrameUniforms>.stride + 255) & ~255
    private var uniforms: any MTLBuffer
    private var uniformCapacity = 4
    /// The cached targets and the uniform buffer, committed only when it changes.
    private let residency: any MTLResidencySet

    private static let colorFormat = MTLPixelFormat.rgba8Unorm_srgb

    /// How many render-target sets are cached (for tests).
    var cachedTargetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return targets.count
    }

    public init(device: RenderDevice) throws {
        self.device = device
        guard let allocator = device.device.makeCommandAllocator(),
              let commandBuffer = device.device.makeCommandBuffer(),
              let event = device.device.makeSharedEvent() else {
            throw Render3DError.resource("command allocator, buffer or event")
        }
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.event = event

        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = ShaderSlot.count
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }

        // Reversed Z: nearer fragments have the larger depth.
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .greater
        dd.isDepthWriteEnabled = true
        guard let w = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        dd.isDepthWriteEnabled = false
        guard let r = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        depthWrite = w
        depthReadOnly = r

        guard let u = device.device.makeBuffer(length: Self.uniformSlot * uniformCapacity,
                                               options: .storageModeShared) else {
            throw Render3DError.resource("frame buffer")
        }
        uniforms = u
        residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocation(u)
        residency.commit()
    }

    private func pipeline(sampleCount: Int, blending: Bool) throws -> any MTLRenderPipelineState {
        let key = PipelineKey(sampleCount: sampleCount, blending: blending)
        if let p = pipelines[key] { return p }
        let p = try device.makeRenderPipeline(vertex: "basicVertex", fragment: "basicFragment",
                                              colorFormat: Self.colorFormat, sampleCount: sampleCount,
                                              blending: blending)
        pipelines[key] = p
        return p
    }

    /// One view (a wrapper over the array form). `background` nil is transparent (premultiplied); otherwise its
    /// linear rgba, like the shader's output.
    public func render(_ model: GPUModel, camera: Camera3D, width: Int, height: Int,
                       background: SIMD4<Float>? = nil, sampleCount: Int = 4) throws -> CGImage {
        let views = [OffscreenView(camera: camera, width: width, height: height, background: background)]
        return try render(model, views: views, sampleCount: sampleCount)[0]
    }

    /// Renders every view in one command buffer (one render pass each) and returns the images in order.
    /// Blocks until the GPU finishes (timeout 10 s → Render3DError.timeout).
    public func render(_ model: GPUModel, views: [OffscreenView], sampleCount: Int = 4) throws -> [CGImage] {
        guard !views.isEmpty else { return [] }
        for v in views where v.width <= 0 || v.height <= 0 {
            throw Render3DError.resource("image size \(v.width)x\(v.height)")
        }
        lock.lock()
        defer { lock.unlock() }

        let samples = device.device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1
        let opaquePipeline = try pipeline(sampleCount: samples, blending: false)
        let blendPipeline = try pipeline(sampleCount: samples, blending: true)

        // Cached targets and uniform slots.
        var residencyChanged = false
        if views.count > uniformCapacity {
            var capacity = uniformCapacity
            while capacity < views.count { capacity *= 2 }
            guard let u = device.device.makeBuffer(length: Self.uniformSlot * capacity,
                                                   options: .storageModeShared) else {
                throw Render3DError.resource("frame buffer")
            }
            residency.removeAllocation(uniforms)
            residency.addAllocation(u)
            uniforms = u
            uniformCapacity = capacity
            residencyChanged = true
        }
        tick += 1
        var keys = [TargetKey]()
        keys.reserveCapacity(views.count)
        for (i, v) in views.enumerated() {
            var slot = 0
            for j in 0..<i where views[j].width == v.width && views[j].height == v.height { slot += 1 }
            let key = TargetKey(width: v.width, height: v.height, samples: samples, slot: slot)
            keys.append(key)
            if targets[key] == nil {
                let t = try makeTargets(key)
                residency.addAllocations([t.color, t.depth, t.resolve])
                targets[key] = t
                residencyChanged = true
            }
            targets[key]!.lastUsed = tick
        }
        if residencyChanged { residency.commit() }

        // Per-view frame data into the renderer's buffer.
        let base = uniforms.contents()
        for (i, v) in views.enumerated() {
            let camera = v.camera
            let forward = simd_normalize(camera.target - camera.position)
            let right = simd_normalize(simd_cross(forward, camera.up))
            let up = simd_cross(right, forward)
            let light = simd_normalize(right * -0.4 + up * 0.6 + -forward * 0.7)
            let aspect = Float(v.width) / Float(v.height)
            let frame = FrameUniforms(viewProjection: camera.projectionMatrix(aspect: aspect) * camera.viewMatrix,
                                      cameraPosition: SIMD4(camera.position, 1), lightDirection: SIMD4(light, 0),
                                      lightColor: SIMD4(1, 1, 1, 0.25))
            base.advanced(by: i * Self.uniformSlot).storeBytes(of: frame, as: FrameUniforms.self)
        }

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        let list = model.drawList
        for (i, v) in views.enumerated() {
            let t = targets[keys[i]]!
            let pass = MTL4RenderPassDescriptor()
            let c0 = pass.colorAttachments[0]!
            c0.texture = t.color
            c0.loadAction = .clear
            if let bg = v.background {
                c0.clearColor = MTLClearColor(red: Double(bg.x * bg.w), green: Double(bg.y * bg.w),
                                              blue: Double(bg.z * bg.w), alpha: Double(bg.w))
            } else {
                c0.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            }
            if samples > 1 {
                c0.resolveTexture = t.resolve
                c0.storeAction = .multisampleResolve
            } else {
                c0.storeAction = .store
            }
            let d0 = pass.depthAttachment!
            d0.texture = t.depth
            d0.loadAction = .clear
            d0.clearDepth = 0
            d0.storeAction = .dontCare

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(v.width),
                                            height: Double(v.height), znear: 0, zfar: 1))
            encoder.setFrontFacing(.counterClockwise)
            // The argument table: bound once per pass.
            argumentTable.setAddress(model.positions.gpuAddress, index: ShaderSlot.positions)
            argumentTable.setAddress(model.attributes.gpuAddress, index: ShaderSlot.attributes)
            argumentTable.setAddress(uniforms.gpuAddress + UInt64(i * Self.uniformSlot), index: ShaderSlot.frame)
            argumentTable.setAddress(model.materials.gpuAddress, index: ShaderSlot.materials)
            argumentTable.setAddress(model.draws.gpuAddress, index: ShaderSlot.draws)
            encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])

            let indexBase = model.indices.gpuAddress
            var cull: Int8 = -1   // 0 back, 1 none, -1 not set yet
            func walk(_ range: Range<Int>) {
                for d in range {
                    let ds: Int8 = list.doubleSided[d] ? 1 : 0
                    if ds != cull {
                        cull = ds
                        encoder.setCullMode(ds == 1 ? .none : .back)
                    }
                    let first = Int(list.firstIndex[d])
                    encoder.drawIndexedPrimitives(primitiveType: .triangle, indexCount: Int(list.indexCount[d]),
                                                  indexType: .uint32, indexBuffer: indexBase + UInt64(first * 4),
                                                  indexBufferLength: model.indexByteCount - first * 4,
                                                  instanceCount: 1, baseVertex: 0, baseInstance: d)
                }
            }
            if list.blendStart > 0 {
                encoder.setRenderPipelineState(opaquePipeline)
                encoder.setDepthStencilState(depthWrite)
                walk(0..<list.blendStart)
            }
            if list.blendStart < list.count {
                encoder.setRenderPipelineState(blendPipeline)
                encoder.setDepthStencilState(depthReadOnly)
                walk(list.blendStart..<list.count)
            }
            encoder.endEncoding()
        }
        commandBuffer.endCommandBuffer()

        eventValue += 1
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: eventValue)
        guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }

        // Read each resolved texture back (sRGB-encoded bytes, premultiplied alpha).
        var images = [CGImage]()
        images.reserveCapacity(views.count)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        for (i, v) in views.enumerated() {
            let bytesPerRow = v.width * 4
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * v.height)
            targets[keys[i]]!.resolve.getBytes(&pixels, bytesPerRow: bytesPerRow,
                                               from: MTLRegionMake2D(0, 0, v.width, v.height), mipmapLevel: 0)
            guard let space, let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let image = CGImage(width: v.width, height: v.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false,
                                      intent: .defaultIntent) else {
                throw Render3DError.resource("output image")
            }
            images.append(image)
        }

        // Drop the least recently used targets beyond the limit (never ones used by this call).
        if targets.count > Self.maxCachedTargets {
            let stale = targets.filter { $0.value.lastUsed < tick }.sorted { $0.value.lastUsed < $1.value.lastUsed }
            var excess = targets.count - Self.maxCachedTargets
            var removed = [any MTLAllocation]()
            for (key, t) in stale where excess > 0 {
                removed += [t.color, t.depth, t.resolve]
                targets[key] = nil
                excess -= 1
            }
            if !removed.isEmpty {
                residency.removeAllocations(removed)
                residency.commit()
            }
        }
        return images
    }

    private func makeTargets(_ key: TargetKey) throws -> Targets {
        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.colorFormat, width: key.width,
                                                                   height: key.height, mipmapped: false)
        resolveDesc.usage = .renderTarget
        resolveDesc.storageMode = .shared
        let msaaDesc = MTLTextureDescriptor()
        msaaDesc.textureType = key.samples > 1 ? .type2DMultisample : .type2D
        msaaDesc.pixelFormat = Self.colorFormat
        msaaDesc.width = key.width
        msaaDesc.height = key.height
        msaaDesc.sampleCount = key.samples
        msaaDesc.usage = .renderTarget
        msaaDesc.storageMode = .private
        let depthDesc = MTLTextureDescriptor()
        depthDesc.textureType = msaaDesc.textureType
        depthDesc.pixelFormat = .depth32Float
        depthDesc.width = key.width
        depthDesc.height = key.height
        depthDesc.sampleCount = key.samples
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private
        guard let resolve = device.device.makeTexture(descriptor: resolveDesc),
              let depth = device.device.makeTexture(descriptor: depthDesc) else {
            throw Render3DError.resource("render targets")
        }
        var color = resolve
        if key.samples > 1 {
            guard let c = device.device.makeTexture(descriptor: msaaDesc) else {
                throw Render3DError.resource("render targets")
            }
            color = c
        }
        return Targets(color: color, depth: depth, resolve: resolve, lastUsed: tick)
    }
}
