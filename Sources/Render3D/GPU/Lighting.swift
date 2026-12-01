import Foundation
import Metal
import simd

/// What the built lighting depends on: the model, the lights, the ground and whether the view mode is a lit one
/// (lit, clay, wireframe; the others skip lights and ground, so their key holds no lights). Lights are fixed in
/// world space, so the camera is not part of it.
struct LightingKey: Equatable {
    var model: UInt64
    var lights: [Light3D]
    var ground: Ground
    var viewModeLit: Bool
}

/// The pure part of the lighting build: matrices and table rows from plain values (no GPU).
enum LightingMath {
    /// The shadow box around the bounds as seen along a light: orthographic, centred on the bounds centre, looking
    /// along `-direction`, half-width `1.05 r`, depth from `-1.5 r` (toward the light) to `+6 r` (past the model, so
    /// the ground behind it is inside). World → clip with xy in -1…1 and z in 0…1 (ordinary Z).
    static func shadowMatrix(direction: SIMD3<Float>, center: SIMD3<Float>, radius: Float) -> simd_float4x4 {
        let r = max(radius, 1e-4)
        let forward = -direction
        let up: SIMD3<Float> = abs(forward.y) < 0.99 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let right = simd_normalize(simd_cross(forward, up))
        let top = simd_cross(right, forward)
        let half = r * 1.05
        let near = -1.5 * r, range = 7.5 * r
        return simd_float4x4(rows: [
            SIMD4(right / half, -simd_dot(right, center) / half),
            SIMD4(top / half, -simd_dot(top, center) / half),
            SIMD4(forward / range, (-near - simd_dot(forward, center)) / range),
            SIMD4(0, 0, 0, 1),
        ])
    }

    /// The top-down contact camera: world xz of a square of half-size `half` around (`cx`, `cz`) → clip xy, the
    /// height above `groundY` (over `heightRange`) → clip z.
    static func contactMatrix(cx: Float, cz: Float, half: Float, groundY: Float, heightRange: Float) -> simd_float4x4 {
        simd_float4x4(rows: [
            SIMD4(1 / half, 0, 0, -cx / half),
            SIMD4(0, 0, -1 / half, cz / half),
            SIMD4(0, 1 / heightRange, 0, -groundY / heightRange),
            SIMD4(0, 0, 0, 1),
        ])
    }
}

/// The GPU resources of the studio light rig, one set per `SceneEncoder`: the shadow-map array, the contact-shadow
/// maps, the three-slot lighting table and the passes' uniforms. A class only because it owns those GPU lifetimes.
/// Each rebuild writes the next slot, so frames in flight never see a table being rewritten.
final class LightingResources {
    static let shadowSize = 2048
    static let contactSize = 512
    static let slotCount = 3
    static let tableStride = (MemoryLayout<LightingGPU>.stride + 255) & ~255
    /// `PassGPU` rows: shadow layer 0, shadow layer 1, contact height, blur horizontal, blur vertical.
    static let passRows = 5
    static let passStride = 256
    /// How far the contact shadow reaches above the ground, in bounds radii.
    static let contactHeight: Float = 0.35

    let device: RenderDevice
    let table: any MTLBuffer
    let passes: any MTLBuffer
    let shadowSampler: any MTLSamplerState
    let linearSampler: any MTLSamplerState

    /// The contact maps: height + its depth for the top-down pass, two ping-pong targets (the last holds the result).
    let contactHeight: any MTLTexture
    let contactDepth: any MTLTexture
    let contactA: any MTLTexture
    let contactB: any MTLTexture
    let contactPass: MTL4RenderPassDescriptor
    let blurPassH: MTL4RenderPassDescriptor
    let blurPassV: MTL4RenderPassDescriptor

    /// The shadow map (depth32Float 2D array, one layer per caster, `Light3D.maxShadowCasters`), made on the first
    /// rebuild that needs a shadow and kept, so no texture in use by a frame in flight is ever freed.
    private(set) var shadowMap: (any MTLTexture)?
    private(set) var shadowPasses: [MTL4RenderPassDescriptor] = []

    private(set) var key: LightingKey?
    /// What the ray-tracing row of the current table holds (`.off` for raster frames).
    private(set) var rayTracingKey = RayTracingKey.off
    /// Rebuilds done since creation (a full rebuild: shadow maps, contact map and table).
    private(set) var rebuilds = 0
    /// Table writes since creation: every rebuild and every ray-tracing-only rewrite (the next slot is `writes % 3`).
    private(set) var writes = 0
    private var currentSlot = 0
    private(set) var lastBuildMilliseconds: Double = 0
    private(set) var currentAddress: MTLGPUAddress

    private let allocations: [any MTLAllocation]

    init(device: RenderDevice) throws {
        self.device = device
        func makeBuffer(_ length: Int) throws -> any MTLBuffer {
            guard let b = device.device.makeBuffer(length: length, options: .storageModeShared) else {
                throw Render3DError.resource("lighting buffer")
            }
            memset(b.contents(), 0, length)
            return b
        }
        table = try makeBuffer(Self.tableStride * Self.slotCount)
        passes = try makeBuffer(Self.passStride * Self.passRows * Self.slotCount)

        let sd = MTLSamplerDescriptor()
        sd.supportArgumentBuffers = true
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.compareFunction = .lessEqual
        sd.sAddressMode = .clampToBorderColor
        sd.tAddressMode = .clampToBorderColor
        sd.borderColor = .opaqueWhite   // outside the shadow box: depth 1, so lit
        let ld = MTLSamplerDescriptor()
        ld.supportArgumentBuffers = true
        ld.minFilter = .linear
        ld.magFilter = .linear
        ld.sAddressMode = .clampToEdge
        ld.tAddressMode = .clampToEdge
        guard let s = device.device.makeSamplerState(descriptor: sd),
              let l = device.device.makeSamplerState(descriptor: ld) else {
            throw Render3DError.resource("lighting samplers")
        }
        shadowSampler = s
        linearSampler = l

        func texture(_ format: MTLPixelFormat, usage: MTLTextureUsage) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Self.contactSize,
                                                             height: Self.contactSize, mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: d) else {
                throw Render3DError.resource("contact shadow texture")
            }
            return t
        }
        contactHeight = try texture(.r16Float, usage: [.renderTarget, .shaderRead])
        contactDepth = try texture(.depth32Float, usage: .renderTarget)
        contactA = try texture(.r16Float, usage: [.renderTarget, .shaderRead])
        contactB = try texture(.r16Float, usage: [.renderTarget, .shaderRead])

        contactPass = MTL4RenderPassDescriptor()
        let c0 = contactPass.colorAttachments[0]!
        c0.texture = contactHeight
        c0.loadAction = .clear
        c0.clearColor = MTLClearColor(red: 1000, green: 0, blue: 0, alpha: 0)   // "very high": no surface here
        c0.storeAction = .store
        let d0 = contactPass.depthAttachment!
        d0.texture = contactDepth
        d0.loadAction = .clear
        d0.clearDepth = 1
        d0.storeAction = .dontCare
        func blur(_ target: any MTLTexture) -> MTL4RenderPassDescriptor {
            let p = MTL4RenderPassDescriptor()
            let a = p.colorAttachments[0]!
            a.texture = target
            a.loadAction = .dontCare   // the full-screen triangle writes every pixel
            a.storeAction = .store
            return p
        }
        blurPassH = blur(contactA)
        blurPassV = blur(contactB)

        allocations = [table, passes, contactHeight, contactDepth, contactA, contactB]
        device.makeResident(allocations)
        currentAddress = table.gpuAddress
    }

    deinit {
        var all = allocations
        if let shadowMap { all.append(shadowMap) }
        device.evict(all)
    }

    /// Makes the shadow-map array (and its per-layer pass descriptors) on first need.
    func ensureShadowMap() throws -> any MTLTexture {
        if let shadowMap { return shadowMap }
        let layers = Light3D.maxShadowCasters
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .depth32Float
        d.width = Self.shadowSize
        d.height = Self.shadowSize
        d.arrayLength = layers
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let t = device.device.makeTexture(descriptor: d) else { throw Render3DError.resource("shadow map") }
        var passes = [MTL4RenderPassDescriptor]()
        for i in 0..<layers {
            let p = MTL4RenderPassDescriptor()
            let a = p.depthAttachment!
            a.texture = t
            a.slice = i
            a.loadAction = .clear
            a.clearDepth = 1
            a.storeAction = .store
            passes.append(p)
        }
        device.makeResident([t])
        shadowMap = t
        shadowPasses = passes
        return t
    }

    /// The slot the next rebuild writes: its table address, and the address of its first pass row.
    var nextSlot: Int { writes % Self.slotCount }
    func tableAddress(slot: Int) -> MTLGPUAddress { table.gpuAddress + UInt64(slot * Self.tableStride) }
    func passAddress(slot: Int, row: Int) -> MTLGPUAddress {
        passes.gpuAddress + UInt64((slot * Self.passRows + row) * Self.passStride)
    }

    /// Builds the table and the pass rows for `key` over `bounds` and writes them into the next slot (CPU, shared
    /// memory). Returns the slot and the number of shadow casters. Doesn't mark the key as built.
    func write(_ key: LightingKey, bounds: Bounds3D, rayTracing: RayTracingGPU = RayTracingGPU())
        throws -> (slot: Int, casters: Int) {
        let center = bounds.center
        let r = max(bounds.radius, 1e-4)
        var lights = [LightGPU](repeating: LightGPU(directionTan: .zero, radianceLayer: SIMD4(0, 0, 0, -1)), count: 4)
        var matrices = [simd_float4x4](repeating: matrix_identity_float4x4, count: 2)
        var casters = 0
        for (i, light) in key.lights.prefix(Light3D.maxCount).enumerated() {
            var layer: Float = -1
            if light.castsShadow && casters < Light3D.maxShadowCasters {
                layer = Float(casters)
                matrices[casters] = LightingMath.shadowMatrix(direction: light.direction, center: center, radius: r)
                casters += 1
            }
            lights[i] = LightGPU(directionTan: SIMD4(light.direction, tan(max(light.softness, 0))),
                                 radianceLayer: SIMD4(light.color * light.intensity, layer))
        }
        let shadowMap = casters > 0 ? try ensureShadowMap() : self.shadowMap

        let ground = key.ground
        let size = bounds.size
        let halfXZ = max(max(size.x, size.z) / 2 * 1.6, r * 0.05)
        let height = max(size.y, 0)
        let heightRange = height * 1.01 + 1e-4
        let maxHeight = Self.contactHeight * r
        let contactRect = SIMD4<Float>(center.x - halfXZ, center.z - halfXZ, 1 / (2 * halfXZ), maxHeight)

        let slot = nextSlot
        let boxSize = 2 * r * 1.05
        let table = LightingGPU(
            lights: (lights[0], lights[1], lights[2], lights[3]),
            shadowMatrix: (matrices[0], matrices[1]),
            ground: SIMD4(bounds.min.y, 4 * r, ground.shadowOpacity, ground.contactShadow),
            contactRect: contactRect,
            shadowParams: SIMD4(1 / Float(Self.shadowSize), boxSize, 7.5 * r, 0.5 * r),
            lightCount: UInt32(min(key.lights.count, Light3D.maxCount)), shadowCount: UInt32(casters),
            groundEnabled: ground.enabled ? 1 : 0, litModes: key.viewModeLit ? 1 : 0,
            shadowMap: (shadowMap ?? device.fallbackTexture).gpuResourceID,
            contactMap: contactB.gpuResourceID, shadowSampler: shadowSampler.gpuResourceID,
            linearClampSampler: linearSampler.gpuResourceID)
        storeTable(table, rayTracing: rayTracing, slot: slot)

        let rows = passes.contents().advanced(by: slot * Self.passRows * Self.passStride)
        func store(_ row: Int, _ p: PassGPU) {
            rows.advanced(by: row * Self.passStride).storeBytes(of: p, as: PassGPU.self)
        }
        for c in 0..<2 { store(c, PassGPU(viewProjection: matrices[c], params: .zero)) }
        let texel = 1 / Float(Self.contactSize)
        let radius = Float(Self.contactSize) * 0.08   // a soft skirt, ~13 % of the model's width beyond its footprint
        store(2, PassGPU(viewProjection: LightingMath.contactMatrix(cx: center.x, cz: center.z, half: halfXZ,
                                                                     groundY: bounds.min.y, heightRange: heightRange),
                         params: SIMD4(bounds.min.y, 0, 0, 0)))
        store(3, PassGPU(viewProjection: matrix_identity_float4x4, params: SIMD4(texel, 0, maxHeight, radius)))
        store(4, PassGPU(viewProjection: matrix_identity_float4x4, params: SIMD4(0, texel, 0, radius)))
        return (slot, casters)
    }

    /// A slot holds the `LightingGPU` row, then the `RayTracingGPU` row.
    private func storeTable(_ t: LightingGPU, rayTracing: RayTracingGPU, slot: Int) {
        let base = table.contents().advanced(by: slot * Self.tableStride)
        base.storeBytes(of: t, as: LightingGPU.self)
        base.advanced(by: MemoryLayout<LightingGPU>.stride).storeBytes(of: rayTracing, as: RayTracingGPU.self)
    }

    /// Marks `key` as built into `slot`: the scene pass binds that table from now on.
    func commit(_ key: LightingKey, rayTracing: RayTracingKey = .off, slot: Int, milliseconds: Double) {
        self.key = key
        rayTracingKey = rayTracing
        rebuilds += 1
        writes += 1
        currentSlot = slot
        lastBuildMilliseconds = milliseconds
        currentAddress = tableAddress(slot: slot)
    }

    /// Writes the current table again with a new ray-tracing row (a raster frame turning into a traced one or back,
    /// new AO settings): the shadow maps and the contact map are untouched. The next slot, so frames in flight never
    /// see a rewrite.
    func rewriteRayTracing(_ rayTracing: RayTracingGPU, key rtKey: RayTracingKey) {
        let slot = nextSlot
        let source = table.contents().advanced(by: currentSlot * Self.tableStride)
        let base = table.contents().advanced(by: slot * Self.tableStride)
        base.copyMemory(from: source, byteCount: MemoryLayout<LightingGPU>.stride)
        base.advanced(by: MemoryLayout<LightingGPU>.stride).storeBytes(of: rayTracing, as: RayTracingGPU.self)
        rayTracingKey = rtKey
        writes += 1
        currentSlot = slot
        currentAddress = tableAddress(slot: slot)
    }

    /// Whether the current table traces rays for `model`.
    func tracesRays(model: UInt64) -> Bool { rayTracingKey.flags != 0 && key?.model == model }

    /// A failed encode leaves nothing built: the next call rebuilds.
    func invalidate() {
        key = nil
        rayTracingKey = .off
    }
}
