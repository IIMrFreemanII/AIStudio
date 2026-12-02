import Foundation
import Metal
import MetalFX
import simd

/// The G-buffer textures the denoiser reads (made by the scene's G-buffer pass at `inputWidth`×`inputHeight`).
struct DenoiserInputs {
    var color: any MTLTexture          // rgba16Float, premultiplied linear HDR, alpha = coverage
    var depth: any MTLTexture          // depth32Float, reversed Z
    var diffuseAlbedo: any MTLTexture  // rgba8Unorm
    var specularAlbedo: any MTLTexture // rgba8Unorm
    var normal: any MTLTexture         // rgba16Float, world unit normal
    var roughness: any MTLTexture      // r16Float
    var motion: any MTLTexture         // rg16Float, pixels toward the previous frame's position (prev − current), y down
    var specularHitDistance: any MTLTexture  // r16Float, world distance of the reflection ray's hit (0: none)
}

/// Per-frame camera and jitter data the scaler needs.
struct DenoiserFrame {
    var jitter: SIMD2<Float>           // the image's pixel shift this frame (x right, y down), input pixels
    var jitterSign: Float = -1         // multiplies `jitter` before it goes to MetalFX's jitterOffsetX/Y
    var worldToView: simd_float4x4
    var viewToClip: simd_float4x4      // unjittered projection, reversed Z
    var resetHistory: Bool
}

/// The alpha resolve's parameters. Mirrored by `DenoiseParams` in Shaders/Denoise.metal.
struct DenoiseParamsGPU {   // 32 bytes
    var inputSize: SIMD2<Float>
    var outputSize: SIMD2<Float>
    var reset: UInt32
    var blend: Float          // weight of the current frame's coverage
    var pad0: UInt32 = 0, pad1: UInt32 = 0
}

/// MetalFX's temporal denoiser and upscaler for one input/output size, followed by a compute pass that rebuilds
/// the alpha channel (MetalFX's output alpha is always 1) and writes the premultiplied HDR result to `output`.
final class DenoisedUpscaler: @unchecked Sendable {
    static func isSupported(_ device: RenderDevice) -> Bool {
        MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX(device.device)
    }

    /// The input size for an output size: each side divided by `scale`, `scale` clamped to the supported range,
    /// rounded, at least 1.
    static func inputSize(outputWidth: Int, outputHeight: Int, scale: Float, minScale: Float,
                          maxScale: Float) -> (width: Int, height: Int) {
        let s = min(max(scale, minScale), maxScale)
        return (max(1, Int((Float(outputWidth) / s).rounded())), max(1, Int((Float(outputHeight) / s).rounded())))
    }

    static func inputSize(outputWidth: Int, outputHeight: Int, scale: Float,
                          device: RenderDevice) -> (width: Int, height: Int) {
        inputSize(outputWidth: outputWidth, outputHeight: outputHeight, scale: scale,
                  minScale: MTLFXTemporalDenoisedScalerDescriptor.supportedInputContentMinScale(device: device.device),
                  maxScale: MTLFXTemporalDenoisedScalerDescriptor.supportedInputContentMaxScale(device: device.device))
    }

    /// Usages the G-buffer textures must include.
    static let inputUsage: MTLTextureUsage = [.renderTarget, .shaderRead]

    private static let slotStride = 256
    private static let slotCount = 3
    private static let blend: Float = 0.2

    let inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int
    /// The latest composited result: rgba16Float premultiplied HDR at the output size, read by the tone-map pass.
    var output: any MTLTexture { outputs[alphaIndex] }
    /// The result of the frame before (frame interpolation reads both).
    var previousOutput: any MTLTexture { outputs[alphaIndex ^ 1] }
    /// The latest resolved coverage (r16Float at the output size) and the one before.
    var alpha: any MTLTexture { alphaHistory[alphaIndex] }
    var previousAlpha: any MTLTexture { alphaHistory[alphaIndex ^ 1] }
    /// Everything this object made that has to be resident (the two outputs, the scaler's output texture, the two
    /// alpha history textures, the params buffer).
    var allocations: [any MTLAllocation]

    private let device: RenderDevice
    private let scaler: any MTL4FXTemporalDenoisedScaler
    private let denoised: any MTLTexture
    /// Ping-pong pairs indexed by `alphaIndex` (this frame's) and `alphaIndex ^ 1` (the frame before).
    private let outputs: [any MTLTexture]
    private let alphaHistory: [any MTLTexture]
    private var alphaIndex = 0
    private let params: any MTLBuffer
    private let pipeline: any MTLComputePipelineState
    private let argumentTable: any MTL4ArgumentTable

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var pipelineCache: [ObjectIdentifier: any MTLComputePipelineState] = [:]

    private static func pipeline(_ device: RenderDevice) throws -> any MTLComputePipelineState {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        let key = ObjectIdentifier(device)
        if let p = pipelineCache[key] { return p }
        let fd = MTL4LibraryFunctionDescriptor()
        fd.name = "denoiseComposite"
        fd.library = device.library
        let desc = MTL4ComputePipelineDescriptor()
        desc.computeFunctionDescriptor = fd
        let p: any MTLComputePipelineState
        do { p = try device.compiler.makeComputePipelineState(descriptor: desc) } catch {
            throw Render3DError.pipeline("denoiseComposite: \(error.localizedDescription)")
        }
        pipelineCache[key] = p
        return p
    }

    init(device: RenderDevice, inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int) throws {
        self.device = device
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight

        let d = MTLFXTemporalDenoisedScalerDescriptor()
        d.colorTextureFormat = .rgba16Float
        d.depthTextureFormat = .depth32Float
        d.motionTextureFormat = .rg16Float
        d.diffuseAlbedoTextureFormat = .rgba8Unorm
        d.specularAlbedoTextureFormat = .rgba8Unorm
        d.normalTextureFormat = .rgba16Float
        d.roughnessTextureFormat = .r16Float
        d.isSpecularHitDistanceTextureEnabled = true
        d.specularHitDistanceTextureFormat = .r16Float
        d.outputTextureFormat = .rgba16Float
        d.inputWidth = inputWidth
        d.inputHeight = inputHeight
        d.outputWidth = outputWidth
        d.outputHeight = outputHeight
        d.requiresSynchronousInitialization = true
        guard let s = d.makeTemporalDenoisedScaler(device: device.device, compiler: device.compiler) else {
            throw Render3DError.resource(
                "MetalFX denoised scaler \(inputWidth)x\(inputHeight) to \(outputWidth)x\(outputHeight)")
        }
        scaler = s

        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: outputWidth,
                                                              height: outputHeight, mipmapped: false)
            td.usage = usage
            td.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: td) else {
                throw Render3DError.resource("denoiser texture")
            }
            return t
        }
        denoised = try texture(.rgba16Float, s.outputTextureUsage)
        outputs = [try texture(.rgba16Float, [.shaderRead, .shaderWrite]),
                   try texture(.rgba16Float, [.shaderRead, .shaderWrite])]
        alphaHistory = [try texture(.r16Float, [.shaderRead, .shaderWrite]),
                        try texture(.r16Float, [.shaderRead, .shaderWrite])]
        guard let buffer = device.device.makeBuffer(length: Self.slotStride * Self.slotCount,
                                                    options: .storageModeShared) else {
            throw Render3DError.resource("denoiser params buffer")
        }
        params = buffer
        pipeline = try Self.pipeline(device)

        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = 1
        td.maxTextureBindCount = 6
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }
        allocations = [outputs[0], outputs[1], denoised, alphaHistory[0], alphaHistory[1], params]

        s.isDepthReversed = true
        s.motionVectorScaleX = 1
        s.motionVectorScaleY = 1
        s.outputTexture = denoised
    }

    /// Encodes the denoiser and the alpha resolve into `commandBuffer`. `fence` must have been updated by the encoder
    /// that wrote `inputs` (after its fragment stage); the scaler waits for and updates it, the composite pass waits
    /// for it and updates it again after its dispatch, so the caller's next encoder waits on the same fence.
    /// `slot` (0..<3) picks the params ring slot of this frame in flight.
    func encode(_ inputs: DenoiserInputs, frame: DenoiserFrame, slot: Int, fence: any MTLFence,
                into commandBuffer: any MTL4CommandBuffer) throws {
        precondition(slot >= 0 && slot < Self.slotCount, "denoiser params slot out of range")
        scaler.colorTexture = inputs.color
        scaler.depthTexture = inputs.depth
        scaler.motionTexture = inputs.motion
        scaler.diffuseAlbedoTexture = inputs.diffuseAlbedo
        scaler.specularAlbedoTexture = inputs.specularAlbedo
        scaler.normalTexture = inputs.normal
        scaler.roughnessTexture = inputs.roughness
        scaler.specularHitDistanceTexture = inputs.specularHitDistance
        scaler.outputTexture = denoised
        scaler.worldToViewMatrix = frame.worldToView
        scaler.viewToClipMatrix = frame.viewToClip
        scaler.jitterOffsetX = frame.jitter.x * frame.jitterSign
        scaler.jitterOffsetY = frame.jitter.y * frame.jitterSign
        scaler.shouldResetHistory = frame.resetHistory
        scaler.fence = fence
        scaler.encode(commandBuffer: commandBuffer)

        alphaIndex ^= 1
        let previous = alphaHistory[alphaIndex ^ 1], next = alphaHistory[alphaIndex], output = outputs[alphaIndex]
        let offset = slot * Self.slotStride
        (params.contents() + offset).storeBytes(
            of: DenoiseParamsGPU(inputSize: SIMD2(Float(inputWidth), Float(inputHeight)),
                                 outputSize: SIMD2(Float(outputWidth), Float(outputHeight)),
                                 reset: frame.resetHistory ? 1 : 0, blend: Self.blend),
            as: DenoiseParamsGPU.self)

        argumentTable.setTexture(inputs.color.gpuResourceID, index: 0)
        argumentTable.setTexture(inputs.motion.gpuResourceID, index: 1)
        argumentTable.setTexture(denoised.gpuResourceID, index: 2)
        argumentTable.setTexture(previous.gpuResourceID, index: 3)
        argumentTable.setTexture(next.gpuResourceID, index: 4)
        argumentTable.setTexture(output.gpuResourceID, index: 5)
        argumentTable.setAddress(params.gpuAddress + UInt64(offset), index: 0)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw Render3DError.resource("denoise encoder")
        }
        // Earlier frames may still read this frame's output and coverage textures (the ping-pong of two frames ago).
        encoder.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .dispatch, visibilityOptions: .device)
        encoder.waitForFence(fence, beforeEncoderStages: .dispatch)
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(argumentTable)
        encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (outputWidth + 7) / 8,
                                                                  height: (outputHeight + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.updateFence(fence, afterEncoderStages: .dispatch)
        encoder.endEncoding()
    }
}
