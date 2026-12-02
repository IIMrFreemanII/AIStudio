import Foundation
import Metal
import simd

/// A `Model3DAsset` on the GPU, laid out like the asset: one buffer per stream (positions, attributes, indices), one
/// material table with bindless texture and sampler handles inside, one per-draw table, and a draw list sorted once
/// by (blend, double-sided, material). Everything stays resident in `device.residency` until deinit. A class only
/// because it owns those GPU lifetimes.
public final class GPUModel: @unchecked Sendable {
    public let bounds: Bounds3D
    /// A process-unique id (never reused, unlike an object's address), so caches can tell models apart.
    let generation: UInt64

    let positions: any MTLBuffer
    let attributes: any MTLBuffer
    let indices: any MTLBuffer
    let indexByteCount: Int
    let materials: any MTLBuffer
    let draws: any MTLBuffer
    /// KHR_texture_transform rows, deduplicated; row 0 is the identity.
    let textureTransforms: any MTLBuffer

    /// The opaque draws as meshlets for the mesh-shader path: the `MeshletGPU` table and its vertex and triangle
    /// streams (see Meshlets.swift).
    let meshlets: any MTLBuffer
    let meshletVertices: any MTLBuffer
    let meshletTriangles: any MTLBuffer
    /// The two mesh draws: the single-sided opaque meshlets (back faces culled) and the double-sided ones. Each row
    /// sits `meshletRangeStride` bytes apart in `meshletRangeTable`.
    let meshletRanges: [MeshletRangeGPU]
    let meshletRangeTable: any MTLBuffer
    static let meshletRangeStride = 256
    /// How long building the meshlets took, milliseconds.
    let meshletBuildMilliseconds: Double

    /// The draw list, struct of arrays, in draw order (the index is `base_instance` and the row in `draws`).
    struct DrawList {
        var firstIndex: [UInt32] = []
        var indexCount: [UInt32] = []
        var doubleSided: [Bool] = []
        /// Draws before this are opaque or mask; from it on they blend.
        var blendStart = 0
        var count: Int { firstIndex.count }
    }
    let drawList: DrawList

    let device: RenderDevice
    /// The ray-tracing acceleration structure (see RayTracing.swift), built lazily the first time a ray-traced frame
    /// needs it, under `accelerationLock` so concurrent callers build it once.
    let accelerationLock = NSLock()
    var accelerationStructure: (any MTLAccelerationStructure)?
    /// How long the build took (encode, GPU and wait), in milliseconds; nil until built.
    var lastBuildMilliseconds: Double?
    /// Owns the textures (the material table only holds their handles).
    private let textures: [any MTLTexture]
    private let allocations: [any MTLAllocation]

    public init(_ asset: Model3DAsset, device: RenderDevice) throws {
        self.device = device
        bounds = asset.bounds
        generation = Self.nextGeneration()
        let mesh = asset.mesh
        let vertexCount = mesh.positions.count

        // Validate once: every index lands inside the streams, every stream is as long as the positions.
        guard mesh.normals.count == vertexCount, mesh.tangents.count == vertexCount, mesh.uv0.count == vertexCount,
              mesh.uv1.count == vertexCount, mesh.colors.count == vertexCount else {
            throw Render3DError.resource("vertex streams differ in length")
        }
        var maxIndex: UInt32 = 0
        for i in mesh.indices where i > maxIndex { maxIndex = i }
        if !mesh.indices.isEmpty, Int(maxIndex) >= vertexCount {
            throw Render3DError.resource("an index points past the \(vertexCount) vertices")
        }

        // Textures: one per (image, colour or data) pair a material uses, decoded in one batch.
        // sRGB for base colour, emissive, sheen colour and specular colour; linear for the rest.
        let materialRows = asset.materials + [PBRMaterial.gltfDefault]
        let imageCount = asset.images.count
        var wanted = [Bool](repeating: false, count: imageCount * 2)   // image * 2 + (srgb ? 1 : 0)
        func want(_ info: TextureInfo?, srgb: Bool) {
            guard let info, asset.textures.indices.contains(info.texture) else { return }
            let image = asset.textures[info.texture].image
            if image >= 0 && image < imageCount { wanted[image * 2 + (srgb ? 1 : 0)] = true }
        }
        for m in materialRows {
            want(m.baseColorTexture, srgb: true)
            want(m.emissiveTexture, srgb: true)
            want(m.sheenColorTexture, srgb: true)
            want(m.specularColorTexture, srgb: true)
            for info in [m.metallicRoughnessTexture, m.normalTexture, m.occlusionTexture, m.clearcoatTexture,
                         m.clearcoatRoughnessTexture, m.clearcoatNormalTexture, m.transmissionTexture,
                         m.thicknessTexture, m.sheenRoughnessTexture, m.specularTexture] {
                want(info, srgb: false)
            }
        }
        var loaded = [(any MTLTexture)?](repeating: nil, count: imageCount * 2)
        var owned: [any MTLTexture] = []
        var requests = [TextureUpload.Request]()
        var requestSlots = [Int]()
        for slot in 0..<wanted.count where wanted[slot] {
            let image = slot / 2
            requests.append(TextureUpload.Request(data: asset.images[image].data, srgb: slot % 2 == 1,
                                                  name: asset.images[image].name ?? String(image)))
            requestSlots.append(slot)
        }
        let uploaded = try TextureUpload.upload(requests, device: device)
        for (i, t) in uploaded.enumerated() {
            loaded[requestSlots[i]] = t
            owned.append(t)
        }

        // Material table (the glTF default last, for ranges whose material is -1) and the texture-transform table,
        // one batch loop. Each material fills every slot with its fallback first; the presence bits say which are real.
        let fallbacks = try PBRResources.shared(device)
        let fallbackSampler = device.fallbackSampler.gpuResourceID
        var defaultSlots = [TextureSlotGPU]()
        for s in 0..<MaterialSlot.count {
            defaultSlots.append(TextureSlotGPU(texture: fallbacks.fallbackTexture(forSlot: s).gpuResourceID,
                                               sampler: fallbackSampler))
        }
        var transformTable = [TextureTransformGPU.identity]
        var transformRows: [TransformKey: UInt32] = [:]
        var rows = [MaterialGPU]()
        rows.reserveCapacity(materialRows.count)
        for m in materialRows {
            var row = MaterialGPU(allSlots: defaultSlots[0])
            for s in 0..<MaterialSlot.count { row.setSlot(s, defaultSlots[s]) }
            row.baseColorFactor = m.baseColorFactor
            row.emissive = SIMD4(m.emissiveFactor, m.emissiveStrength)
            row.attenuation = SIMD4(m.attenuationColor, m.attenuationDistance ?? 0)
            row.sheen = SIMD4(m.sheenColorFactor, m.sheenRoughnessFactor)
            row.specular = SIMD4(m.specularColorFactor, m.specularFactor)
            row.metallic = m.metallicFactor
            row.roughness = m.roughnessFactor
            row.normalScale = m.normalScale
            row.occlusionStrength = m.occlusionStrength
            row.alphaCutoff = m.alphaCutoff
            row.ior = m.ior
            row.transmission = m.transmissionFactor
            row.thickness = m.thicknessFactor
            row.clearcoat = m.clearcoatFactor
            row.clearcoatRoughness = m.clearcoatRoughnessFactor
            if m.alphaMode == .mask { row.flags |= MaterialGPU.alphaMask }
            if m.alphaMode == .blend { row.flags |= MaterialGPU.alphaBlend }
            if m.unlit { row.flags |= MaterialGPU.unlit }
            if m.doubleSided { row.flags |= MaterialGPU.doubleSided }
            for s in 0..<MaterialSlot.count {
                guard let info = Self.textureInfo(m, slot: s), asset.textures.indices.contains(info.texture) else {
                    continue
                }
                let ref = asset.textures[info.texture]
                guard ref.image >= 0 && ref.image < imageCount,
                      let t = loaded[ref.image * 2 + (MaterialSlot.isSRGB(s) ? 1 : 0)] else { continue }
                var transform: UInt32 = 0
                if let tt = info.transform {
                    let gpuRow = TextureTransformGPU(tt)
                    let key = TransformKey(gpuRow)
                    if let hit = transformRows[key] {
                        transform = hit
                    } else {
                        transform = UInt32(transformTable.count)
                        transformRows[key] = transform
                        transformTable.append(gpuRow)
                    }
                }
                row.setSlot(s, TextureSlotGPU(texture: t.gpuResourceID,
                                              sampler: device.sampler(ref.sampler).gpuResourceID,
                                              transform: transform, texCoord: info.texCoord == 1 ? 1 : 0))
                row.flags |= MaterialGPU.slotPresent(s)
            }
            if m.clearcoatFactor > 0 || m.clearcoatTexture != nil { row.flags |= MaterialGPU.hasClearcoat }
            if m.sheenColorFactor != .zero || m.sheenColorTexture != nil { row.flags |= MaterialGPU.hasSheen }
            if m.transmissionFactor > 0 || m.transmissionTexture != nil { row.flags |= MaterialGPU.hasTransmission }
            rows.append(row)
        }

        // Draw list: one draw per range with a triangle, sorted by (blend, double-sided, material).
        let defaultMaterial = asset.materials.count
        struct Keyed { var key: UInt64; var range: Int }
        let groups: [UInt64] = materialRows.map { ($0.alphaMode == .blend ? 2 : 0) + ($0.doubleSided ? 1 : 0) }
        var keyed = [Keyed]()
        keyed.reserveCapacity(asset.primitives.count)
        for (i, r) in asset.primitives.enumerated() where r.indexCount >= 3 {
            guard Int(r.firstIndex) + Int(r.indexCount) <= mesh.indices.count else {
                throw Render3DError.resource("primitive \(i) reaches past the index stream")
            }
            let mi = r.material >= 0 && Int(r.material) < defaultMaterial ? Int(r.material) : defaultMaterial
            keyed.append(Keyed(key: groups[mi] << 32 | UInt64(mi), range: i))
        }
        keyed.sort { $0.key != $1.key ? $0.key < $1.key : $0.range < $1.range }
        var list = DrawList()
        list.firstIndex.reserveCapacity(keyed.count)
        list.indexCount.reserveCapacity(keyed.count)
        list.doubleSided.reserveCapacity(keyed.count)
        var drawRows = [DrawGPU]()
        drawRows.reserveCapacity(keyed.count)
        var blendStart = keyed.count
        for (n, k) in keyed.enumerated() {
            let r = asset.primitives[k.range]
            list.firstIndex.append(r.firstIndex)
            list.indexCount.append(r.indexCount)
            list.doubleSided.append(k.key >> 32 & 1 == 1)
            drawRows.append(DrawGPU(material: UInt32(truncatingIfNeeded: k.key), firstIndex: r.firstIndex,
                                    flags: r.quadPairs ? DrawGPU.quadEdgesBit : 0))
            if k.key >> 33 & 1 == 1 && blendStart == keyed.count { blendStart = n }
        }
        list.blendStart = blendStart
        drawList = list

        // Meshlets of the opaque draws. The draw order puts single-sided draws before double-sided ones, so each kind
        // is one contiguous meshlet range: one mesh draw per cull mode.
        let buildStart = DispatchTime.now().uptimeNanoseconds
        let opaque = 0..<list.blendStart
        let meshletData = MeshletData.build(positions: mesh.positions, indices: mesh.indices,
                                            firstIndex: Array(list.firstIndex[opaque]),
                                            indexCount: Array(list.indexCount[opaque]),
                                            doubleSided: Array(list.doubleSided[opaque]))
        meshletBuildMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - buildStart) / 1e6
        let doubleStart = list.doubleSided[opaque].firstIndex(of: true) ?? list.blendStart
        let meshletTotal = UInt32(meshletData.meshlets.count)
        let split = doubleStart < list.blendStart ? meshletData.firstMeshlet[doubleStart] : meshletTotal
        meshletRanges = [MeshletRangeGPU(first: 0, count: split),
                         MeshletRangeGPU(first: split, count: meshletTotal - split)]

        // Vertex attributes packed in one pass over the streams.
        var packed = [VertexAttributes]()
        packed.reserveCapacity(vertexCount)
        for i in 0..<vertexCount {
            let c = mesh.colors[i]
            packed.append(VertexAttributes(tangent: mesh.tangents[i], normal: mesh.normals[i],
                                           color: Self.packUnorm8(c), uv0: mesh.uv0[i], uv1: mesh.uv1[i]))
        }

        // One buffer per stream.
        func buffer<T>(_ array: [T], _ what: String) throws -> any MTLBuffer {
            let length = array.count * MemoryLayout<T>.stride
            let b = array.withUnsafeBytes {
                device.device.makeBuffer(bytes: $0.baseAddress ?? UnsafeRawPointer(bitPattern: 16)!,
                                         length: max(length, 16), options: .storageModeShared)
            }
            guard let b else { throw Render3DError.resource("\(what) buffer") }
            return b
        }
        positions = try buffer(mesh.positions, "positions")
        attributes = try buffer(packed, "attributes")
        indices = try buffer(mesh.indices, "indices")
        indexByteCount = mesh.indices.count * 4
        materials = try buffer(rows, "materials")
        draws = try buffer(drawRows, "draws")
        textureTransforms = try buffer(transformTable, "texture transforms")
        meshlets = try buffer(meshletData.meshlets, "meshlets")
        meshletVertices = try buffer(meshletData.vertices, "meshlet vertices")
        meshletTriangles = try buffer(meshletData.triangles, "meshlet triangles")
        guard let rangeTable = device.device.makeBuffer(length: Self.meshletRangeStride * meshletRanges.count,
                                                        options: .storageModeShared) else {
            throw Render3DError.resource("meshlet range buffer")
        }
        for (i, r) in meshletRanges.enumerated() {
            rangeTable.contents().advanced(by: i * Self.meshletRangeStride).storeBytes(of: r, as: MeshletRangeGPU.self)
        }
        meshletRangeTable = rangeTable

        textures = owned
        allocations = [positions, attributes, indices, materials, draws, textureTransforms, meshlets, meshletVertices,
                       meshletTriangles, rangeTable] + owned
        device.makeResident(allocations)
    }

    deinit {
        device.evict(allocations + (accelerationStructure.map { [$0] } ?? []))
    }

    private static let generationLock = NSLock()
    nonisolated(unsafe) private static var generationCounter: UInt64 = 0

    private static func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generationCounter += 1
        return generationCounter
    }

    /// The material's texture for `slot` (the `MaterialSlot` order).
    private static func textureInfo(_ m: PBRMaterial, slot: Int) -> TextureInfo? {
        switch slot {
        case MaterialSlot.baseColor: m.baseColorTexture
        case MaterialSlot.metallicRoughness: m.metallicRoughnessTexture
        case MaterialSlot.normal: m.normalTexture
        case MaterialSlot.occlusion: m.occlusionTexture
        case MaterialSlot.emissive: m.emissiveTexture
        case MaterialSlot.clearcoat: m.clearcoatTexture
        case MaterialSlot.clearcoatRoughness: m.clearcoatRoughnessTexture
        case MaterialSlot.clearcoatNormal: m.clearcoatNormalTexture
        case MaterialSlot.transmission: m.transmissionTexture
        case MaterialSlot.thickness: m.thicknessTexture
        case MaterialSlot.sheenColor: m.sheenColorTexture
        case MaterialSlot.sheenRoughness: m.sheenRoughnessTexture
        case MaterialSlot.specular: m.specularTexture
        default: m.specularColorTexture
        }
    }

    /// A transform row's six floats as a hashable key.
    private struct TransformKey: Hashable {
        var a: SIMD4<Float>, b: SIMD4<Float>, c: SIMD4<Float>
        init(_ t: TextureTransformGPU) { a = t.column0; b = t.column1; c = t.column2 }
    }

    /// RGBA8 unorm, R in the low byte, components clamped to 0...1 and rounded.
    @inline(__always)
    static func packUnorm8(_ c: SIMD4<Float>) -> UInt32 {
        let v = (c.clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 1)) * 255 + 0.5)
        return UInt32(v.x) | UInt32(v.y) << 8 | UInt32(v.z) << 16 | UInt32(v.w) << 24
    }
}
