import CoreGraphics
import Foundation
import Metal
import simd

/// Renders a model to an image without a window (agent pictures, thumbnails, tests). Safe to call from any thread;
/// renders are serialized.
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

    private static let colorFormat = MTLPixelFormat.rgba8Unorm_srgb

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
        td.maxBufferBindCount = 3
        td.maxTextureBindCount = 1
        td.maxSamplerStateBindCount = 1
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

    /// `background` nil is transparent (premultiplied); otherwise its linear rgba, like the shader's output.
    /// Blocks until the GPU finishes (timeout 10 s → Render3DError.timeout).
    public func render(_ model: GPUModel, camera: Camera3D, width: Int, height: Int,
                       background: SIMD4<Float>? = nil, sampleCount: Int = 4) throws -> CGImage {
        guard width > 0, height > 0 else { throw Render3DError.resource("image size \(width)x\(height)") }
        lock.lock()
        defer { lock.unlock() }

        let samples = device.device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1
        let opaquePipeline = try pipeline(sampleCount: samples, blending: false)
        let blendPipeline = try pipeline(sampleCount: samples, blending: true)

        // Targets: MSAA colour and depth (private), resolved into a shared single-sample texture.
        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.colorFormat, width: width,
                                                                   height: height, mipmapped: false)
        resolveDesc.usage = .renderTarget
        resolveDesc.storageMode = .shared
        let msaaDesc = MTLTextureDescriptor()
        msaaDesc.textureType = samples > 1 ? .type2DMultisample : .type2D
        msaaDesc.pixelFormat = Self.colorFormat
        msaaDesc.width = width
        msaaDesc.height = height
        msaaDesc.sampleCount = samples
        msaaDesc.usage = .renderTarget
        msaaDesc.storageMode = .private
        let depthDesc = MTLTextureDescriptor()
        depthDesc.textureType = msaaDesc.textureType
        depthDesc.pixelFormat = .depth32Float
        depthDesc.width = width
        depthDesc.height = height
        depthDesc.sampleCount = samples
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private
        guard let resolve = device.device.makeTexture(descriptor: resolveDesc),
              let depth = device.device.makeTexture(descriptor: depthDesc) else {
            throw Render3DError.resource("render targets")
        }
        let color: any MTLTexture
        if samples > 1 {
            guard let c = device.device.makeTexture(descriptor: msaaDesc) else {
                throw Render3DError.resource("render targets")
            }
            color = c
        } else {
            color = resolve
        }

        // Frame data.
        let forward = simd_normalize(camera.target - camera.position)
        let right = simd_normalize(simd_cross(forward, camera.up))
        let up = simd_cross(right, forward)
        let light = simd_normalize(right * -0.4 + up * 0.6 + -forward * 0.7)
        let aspect = Float(width) / Float(height)
        var frame = FrameUniforms(viewProjection: camera.projectionMatrix(aspect: aspect) * camera.viewMatrix,
                                  cameraPosition: SIMD4(camera.position, 1), lightDirection: SIMD4(light, 0),
                                  lightColor: SIMD4(1, 1, 1, 0.25))
        guard let frameBuffer = device.device.makeBuffer(bytes: &frame, length: MemoryLayout<FrameUniforms>.stride,
                                                         options: .storageModeShared) else {
            throw Render3DError.resource("frame buffer")
        }

        // Everything this one render touches that isn't in the device's long-lived set.
        let perRender = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        perRender.addAllocations([resolve, color, depth, frameBuffer])
        perRender.commit()

        let pass = MTL4RenderPassDescriptor()
        let c0 = pass.colorAttachments[0]!
        c0.texture = color
        c0.loadAction = .clear
        if let bg = background {
            c0.clearColor = MTLClearColor(red: Double(bg.x * bg.w), green: Double(bg.y * bg.w),
                                          blue: Double(bg.z * bg.w), alpha: Double(bg.w))
        } else {
            c0.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        if samples > 1 {
            c0.resolveTexture = resolve
            c0.storeAction = .multisampleResolve
        } else {
            c0.storeAction = .store
        }
        let d0 = pass.depthAttachment!
        d0.texture = depth
        d0.loadAction = .clear
        d0.clearDepth = 0
        d0.storeAction = .dontCare

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(perRender)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("render encoder")
        }
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height),
                                        znear: 0, zfar: 1))
        encoder.setFrontFacing(.counterClockwise)
        encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
        argumentTable.setAddress(frameBuffer.gpuAddress, index: ShaderSlot.frame)

        func draw(_ p: GPUModel.Primitive) {
            argumentTable.setAddress(p.vertexBuffer.gpuAddress, index: ShaderSlot.vertices)
            argumentTable.setAddress(p.materialBuffer.gpuAddress, index: ShaderSlot.material)
            argumentTable.setTexture((p.baseColorTexture ?? device.fallbackTexture).gpuResourceID,
                                     index: ShaderSlot.baseColorTexture)
            argumentTable.setSamplerState(p.sampler.gpuResourceID, index: ShaderSlot.sampler)
            encoder.setCullMode(p.doubleSided ? .none : .back)
            encoder.drawIndexedPrimitives(primitiveType: .triangle, indexCount: p.indexCount, indexType: .uint32,
                                          indexBuffer: p.indexBuffer.gpuAddress,
                                          indexBufferLength: p.indexBuffer.length)
        }
        encoder.setRenderPipelineState(opaquePipeline)
        encoder.setDepthStencilState(depthWrite)
        for p in model.primitives where p.alphaMode != .blend { draw(p) }
        encoder.setRenderPipelineState(blendPipeline)
        encoder.setDepthStencilState(depthReadOnly)
        for p in model.primitives where p.alphaMode == .blend { draw(p) }
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()

        eventValue += 1
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: eventValue)
        guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }

        // Read the resolved texture back (sRGB-encoded bytes, premultiplied alpha).
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        resolve.getBytes(&pixels, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height),
                         mipmapLevel: 0)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else {
            throw Render3DError.resource("output image")
        }
        return image
    }
}
