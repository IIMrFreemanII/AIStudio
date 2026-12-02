import Foundation
import Metal
import MetalFX
import simd

/// What the interpolator reads: the last two denoised frames (output size) and the newer frame's G-buffer depth and
/// motion (input size).
struct InterpolationInputs {
    var color: any MTLTexture           // rgba16Float premultiplied HDR, the newer frame
    var previousColor: any MTLTexture   // the same, the frame before
    var alpha: (any MTLTexture)?        // r16Float coverage of `color` (only with a transparent background)
    var previousAlpha: (any MTLTexture)?
    var depth: any MTLTexture           // depth32Float, reversed Z
    var motion: any MTLTexture          // rg16Float, input pixels toward the previous frame's position, y down
}

/// The newer frame's camera, jitter and timing.
struct InterpolationFrame {
    var jitter: SIMD2<Float>            // the G-buffer's pixel shift (x right, y down), input pixels
    var jitterSign: Float = 1
    var worldToView: simd_float4x4
    var viewToClip: simd_float4x4       // unjittered projection, reversed Z
    var near: Float, far: Float
    var fieldOfView: Float              // degrees, vertical
    var aspect: Float
    var deltaTime: Float                // seconds between the two frames
    var resetHistory: Bool
}

/// Auto mode's decision, from GPU frame times: interpolate once the traced frames stop fitting in a display refresh,
/// stop once they fit easily again. It switches only after `streak` frames in a row agree, so a one-off slow frame
/// (the first one builds pipelines, lighting and MetalFX state) doesn't turn it on, and with the gap between the two
/// thresholds it doesn't flip every frame. Plain data, testable without a GPU.
struct FrameInterpolationPolicy: Equatable {
    /// The last measured GPU time of a moving (denoised) frame, milliseconds; nil before the first.
    var frameMilliseconds: Double?
    var active = false
    /// Frames in a row above the on threshold, and below the off threshold.
    private var slowFrames = 0, fastFrames = 0

    static let streak = 4
    /// Turn on above this share of the display interval, off below the lower one.
    static let onShare = 0.9
    static let offShare = 0.55

    mutating func record(frameMilliseconds ms: Double, displayInterval: Double) {
        frameMilliseconds = ms
        let interval = displayInterval * 1000
        slowFrames = ms > interval * Self.onShare ? slowFrames + 1 : 0
        fastFrames = ms < interval * Self.offShare ? fastFrames + 1 : 0
        if !active && slowFrames >= Self.streak { active = true }
        else if active && fastFrames >= Self.streak { active = false }
    }

    mutating func reset() { self = FrameInterpolationPolicy() }
}

/// MetalFX's frame interpolator for one input/output size: makes the frame halfway between the last two denoised
/// frames. Its output alpha is always 1, so with a transparent background a second interpolator carries the coverage
/// (r16Float) and a compute pass puts the two together.
final class FrameInterpolator: @unchecked Sendable {
    static func isSupported(_ device: RenderDevice) -> Bool {
        MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device.device)
    }

    /// MetalFX passes the newest frame through until it has this many frames after a reset (measured: the third
    /// encode is the first in-between frame).
    static let warmUpFrames = 3

    let inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int
    /// Whether the coverage is interpolated too (transparent backgrounds).
    let withAlpha: Bool
    /// The in-between frame for the tone-map pass: rgba16Float premultiplied HDR at the output size.
    var output: any MTLTexture { composite ?? interpolatedColor }
    /// Everything this object made that has to be resident.
    let allocations: [any MTLAllocation]
    /// Encodes since the last reset (counts up to `warmUpFrames`).
    private(set) var framesSinceReset = 0

    private let color: any MTL4FXFrameInterpolator
    private let coverage: (any MTL4FXFrameInterpolator)?
    private let interpolatedColor: any MTLTexture
    private let interpolatedAlpha: (any MTLTexture)?
    private let composite: (any MTLTexture)?
    private let pipeline: (any MTLComputePipelineState)?
    private let argumentTable: (any MTL4ArgumentTable)?

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var pipelineCache: [ObjectIdentifier: any MTLComputePipelineState] = [:]

    private static func pipeline(_ device: RenderDevice) throws -> any MTLComputePipelineState {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        let key = ObjectIdentifier(device)
        if let p = pipelineCache[key] { return p }
        let fd = MTL4LibraryFunctionDescriptor()
        fd.name = "interpolationComposite"
        fd.library = device.library
        let desc = MTL4ComputePipelineDescriptor()
        desc.computeFunctionDescriptor = fd
        let p: any MTLComputePipelineState
        do { p = try device.compiler.makeComputePipelineState(descriptor: desc) } catch {
            throw Render3DError.pipeline("interpolationComposite: \(error.localizedDescription)")
        }
        pipelineCache[key] = p
        return p
    }

    private static func makeInterpolator(_ format: MTLPixelFormat, device: RenderDevice, inputWidth: Int,
                                         inputHeight: Int, outputWidth: Int,
                                         outputHeight: Int) throws -> any MTL4FXFrameInterpolator {
        let d = MTLFXFrameInterpolatorDescriptor()
        d.colorTextureFormat = format
        d.outputTextureFormat = format
        d.depthTextureFormat = .depth32Float
        d.motionTextureFormat = .rg16Float
        d.inputWidth = inputWidth
        d.inputHeight = inputHeight
        d.outputWidth = outputWidth
        d.outputHeight = outputHeight
        guard let i = d.makeFrameInterpolator(device: device.device, compiler: device.compiler) else {
            throw Render3DError.resource(
                "MetalFX frame interpolator \(inputWidth)x\(inputHeight) to \(outputWidth)x\(outputHeight)")
        }
        i.isDepthReversed = true
        i.motionVectorScaleX = 1
        i.motionVectorScaleY = 1
        return i
    }

    init(device: RenderDevice, inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int,
         withAlpha: Bool) throws {
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.withAlpha = withAlpha

        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: outputWidth,
                                                              height: outputHeight, mipmapped: false)
            td.usage = usage
            td.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: td) else {
                throw Render3DError.resource("interpolation texture")
            }
            return t
        }
        color = try Self.makeInterpolator(.rgba16Float, device: device, inputWidth: inputWidth,
                                          inputHeight: inputHeight, outputWidth: outputWidth,
                                          outputHeight: outputHeight)
        interpolatedColor = try texture(.rgba16Float, color.outputTextureUsage.union(.shaderRead))
        var allocations: [any MTLAllocation] = [interpolatedColor]
        if withAlpha {
            let c = try Self.makeInterpolator(.r16Float, device: device, inputWidth: inputWidth,
                                              inputHeight: inputHeight, outputWidth: outputWidth,
                                              outputHeight: outputHeight)
            let a = try texture(.r16Float, c.outputTextureUsage.union(.shaderRead))
            let out = try texture(.rgba16Float, [.shaderRead, .shaderWrite])
            let td = MTL4ArgumentTableDescriptor()
            td.maxTextureBindCount = 3
            let table: any MTL4ArgumentTable
            do { table = try device.device.makeArgumentTable(descriptor: td) } catch {
                throw Render3DError.resource("argument table: \(error.localizedDescription)")
            }
            table.setTexture(interpolatedColor.gpuResourceID, index: 0)
            table.setTexture(a.gpuResourceID, index: 1)
            table.setTexture(out.gpuResourceID, index: 2)
            coverage = c
            interpolatedAlpha = a
            composite = out
            pipeline = try Self.pipeline(device)
            argumentTable = table
            allocations += [a, out]
        } else {
            coverage = nil
            interpolatedAlpha = nil
            composite = nil
            pipeline = nil
            argumentTable = nil
        }
        self.allocations = allocations
    }

    /// Usages the color inputs must include (the denoiser's outputs and coverage textures).
    var inputUsage: MTLTextureUsage { color.colorTextureUsage.union(coverage?.colorTextureUsage ?? []) }

    /// Encodes the in-between frame into `output`. `fence` must have been updated by the encoder that wrote the
    /// inputs; the interpolators wait for and update it, and so does the alpha composite, so the caller's next
    /// encoder waits on the same fence. Returns whether `output` is an in-between frame (false while MetalFX warms
    /// up after a reset, when it passes the newest frame through).
    @discardableResult
    func encode(_ inputs: InterpolationInputs, frame: InterpolationFrame, fence: any MTLFence,
                into commandBuffer: any MTL4CommandBuffer) throws -> Bool {
        framesSinceReset = frame.resetHistory ? 1 : min(framesSinceReset + 1, Self.warmUpFrames)
        func configure(_ i: any MTL4FXFrameInterpolator, _ current: any MTLTexture, _ previous: any MTLTexture,
                       _ out: any MTLTexture) {
            i.colorTexture = current
            i.prevColorTexture = previous
            i.depthTexture = inputs.depth
            i.motionTexture = inputs.motion
            i.outputTexture = out
            i.deltaTime = frame.deltaTime
            i.nearPlane = frame.near
            i.farPlane = frame.far
            i.fieldOfView = frame.fieldOfView
            i.aspectRatio = frame.aspect
            i.jitterOffsetX = frame.jitter.x * frame.jitterSign
            i.jitterOffsetY = frame.jitter.y * frame.jitterSign
            if #available(macOS 27, *) {
                i.worldToViewMatrix = frame.worldToView
                i.viewToClipMatrix = frame.viewToClip
            }
            i.shouldResetHistory = frame.resetHistory
            i.fence = fence
            i.encode(commandBuffer: commandBuffer)
        }
        configure(color, inputs.color, inputs.previousColor, interpolatedColor)
        if let coverage, let interpolatedAlpha, let composite, let pipeline, let argumentTable {
            guard let alpha = inputs.alpha, let previousAlpha = inputs.previousAlpha else {
                throw Render3DError.resource("interpolation coverage inputs")
            }
            configure(coverage, alpha, previousAlpha, interpolatedAlpha)
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                throw Render3DError.resource("interpolation encoder")
            }
            // The previous frame's tone-map pass may still read `composite`.
            encoder.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .dispatch,
                            visibilityOptions: .device)
            encoder.waitForFence(fence, beforeEncoderStages: .dispatch)
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(argumentTable)
            encoder.dispatchThreadgroups(threadgroupsPerGrid: MTLSize(width: (composite.width + 7) / 8,
                                                                      height: (composite.height + 7) / 8, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            encoder.updateFence(fence, afterEncoderStages: .dispatch)
            encoder.endEncoding()
        }
        return framesSinceReset >= Self.warmUpFrames
    }
}
