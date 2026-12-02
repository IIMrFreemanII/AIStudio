import Foundation
import Testing
import simd
@testable import Render3D

private let gbufferGPU = RenderDevice.shared?.supportsRayTracing == true

/// The G-buffer pass of a denoised ray-traced frame: albedos, normal, roughness and motion next to the colour.
struct GBufferTests {
    private static let size = 128

    private static func cube() throws -> (asset: Model3DAsset, model: GPUModel, renderer: OffscreenRenderer) {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        return (asset, try GPUModel(asset, device: device), try OffscreenRenderer(device: device))
    }

    private static func settings(view: RenderSettings.ViewMode = .clay,
                                 background: RenderSettings.Background = .transparent) -> RenderSettings {
        var s = PBRKit.settings(background: background, view: view)
        s.rayTracing = RayTracing(enabled: true, samples: 1)
        return s
    }

    private static func at(_ a: [Float], _ x: Int, _ y: Int, _ components: Int) -> ArraySlice<Float> {
        let i = (y * size + x) * components
        return a[i..<i + components]
    }

    /// The camera orbited about its target around +Y by `angle` radians.
    private static func orbited(_ c: Camera3D, by angle: Float) -> Camera3D {
        var o = c
        let d = c.position - c.target
        let (s, k) = (sin(angle), cos(angle))
        o.position = c.target + SIMD3(d.x * k + d.z * s, d.y, -d.x * s + d.z * k)
        return o
    }

    // MARK: Layout (no GPU)

    @Test func gbufferFormatsAreTheDecidedSeven() {
        #expect(GBufferTargets.colorFormats == [.rgba16Float, .rgba8Unorm, .rgba8Unorm, .rgba16Float, .r16Float,
                                                .rg16Float, .r16Float])
    }

    @Test func jitterIsStoredAsAnImageShiftWithYDown() throws {
        let device = try #require(RenderDevice.shared)
        let scene = try SceneEncoder(device: device)
        let env = try PBRKit.uniform(1)
        let camera = Camera3D(position: SIMD3(0, 0, 3), target: .zero)
        let none = scene.frameUniforms(camera: camera, aspect: 1, settings: .init(), environment: env)
        #expect(none.jitterAndSize == .zero)
        #expect(none.previousViewProjection == none.unjitteredViewProjection)
        #expect(none.unjitteredViewProjection == none.viewProjection)
        let n = 5
        let j = SceneEncoder.jitter(sample: n)
        let f = scene.frameUniforms(camera: camera, aspect: 1, settings: .init(), environment: env, sample: n,
                                    size: (64, 32))
        #expect(f.jitterAndSize == SIMD4(j.x, -j.y, 64, 32))
        #expect(f.viewProjection != f.unjitteredViewProjection)
    }

    // MARK: Values

    @Test(.enabled(if: gbufferGPU)) func clayCentreHasAlbedoRoughnessAndNormal() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        let g = try renderer.renderGBufferForTesting(model, camera: camera, previous: nil, settings: Self.settings(),
                                                     width: Self.size, height: Self.size)
        let c = Self.size / 2
        let diffuse = Self.at(g.diffuseAlbedo, c, c, 4)
        #expect(abs(diffuse[diffuse.startIndex] - 0.8) < 0.02)
        #expect(abs(diffuse[diffuse.startIndex + 2] - 0.8) < 0.02)
        #expect(abs(g.roughness[c * Self.size + c] - 0.7) < 0.02)
        let n = Self.at(g.normal, c, c, 4)
        let normal = SIMD3(n[n.startIndex], n[n.startIndex + 1], n[n.startIndex + 2])
        #expect(abs(simd_length(normal) - 1) < 0.01)
        #expect(simd_dot(normal, simd_normalize(camera.position - camera.target)) > 0)
        let specular = Self.at(g.specularAlbedo, c, c, 4)
        #expect(specular[specular.startIndex] > 0.01 && specular[specular.startIndex] < 0.2)
        #expect(Self.at(g.color, c, c, 4).last! > 0.99)
        #expect(g.depth[c * Self.size + c] > 0)

        let corner = Self.at(g.color, 2, 2, 4)
        #expect(corner.last! == 0)
        let clear = Self.at(g.diffuseAlbedo, 2, 2, 4)
        #expect(clear.allSatisfy { abs($0 - 1) < 1e-6 })
        #expect(g.depth[2 * Self.size + 2] == 0)
    }

    // MARK: Motion

    @Test(.enabled(if: gbufferGPU)) func motionIsZeroWithoutMovementAndMatchesTheCPUWhenOrbited() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        let s = Self.settings()
        let still = try renderer.renderGBufferForTesting(model, camera: camera, previous: camera, settings: s,
                                                         width: Self.size, height: Self.size)
        var covered = 0
        for p in 0..<Self.size * Self.size where still.color[p * 4 + 3] > 0.5 {
            covered += 1
            #expect(simd_length(SIMD2(still.motion[p * 2], still.motion[p * 2 + 1])) < 0.05)
        }
        #expect(covered > 1000)

        let previous = Self.orbited(camera, by: 0.05)
        let sample = 1
        let g = try renderer.renderGBufferForTesting(model, camera: camera, previous: previous, settings: s,
                                                     width: Self.size, height: Self.size, sample: sample)
        // The world point at the centre pixel: the ray through its centre, shifted back by this frame's jitter,
        // against the cube's bounds.
        let w = Float(Self.size)
        let jitter = SceneEncoder.jitter(sample: sample)
        let c = Self.size / 2
        let pixel = SIMD2<Float>(Float(c) + 0.5 - jitter.x, Float(c) + 0.5 + jitter.y)
        let vp = camera.projectionMatrix(aspect: 1) * camera.viewMatrix
        let ndcX: Float = pixel.x / w * 2 - 1
        let ndcY: Float = 1 - pixel.y / w * 2
        let far = vp.inverse * SIMD4<Float>(ndcX, ndcY, 0.01, 1)
        let dir = simd_normalize(far.xyz / far.w - camera.position)
        let b = asset.bounds
        let t0 = (b.min - camera.position) / dir, t1 = (b.max - camera.position) / dir
        let tNear = max(max(min(t0.x, t1.x), min(t0.y, t1.y)), min(t0.z, t1.z))
        let hit = camera.position + dir * tNear
        func toPixel(_ cam: Camera3D) -> SIMD2<Float> {
            let clip = cam.projectionMatrix(aspect: 1) * cam.viewMatrix * SIMD4(hit, 1)
            let nx: Float = clip.x / clip.w, ny: Float = clip.y / clip.w
            return SIMD2<Float>((nx * 0.5 + 0.5) * w, (0.5 - ny * 0.5) * w)
        }
        let expected = toPixel(previous) - toPixel(camera)
        let got = SIMD2(g.motion[(c * Self.size + c) * 2], g.motion[(c * Self.size + c) * 2 + 1])
        #expect(simd_length(expected) > 1)   // the orbit really moves the centre
        #expect(simd_length(got - expected) < 0.5)
    }

    // MARK: Ground

    @Test(.enabled(if: gbufferGPU)) func theGroundMasksTheGBufferButDarkensTheColour() throws {
        let (asset, model, renderer) = try Self.cube()
        let b = asset.bounds
        let camera = Camera3D.framing(b, azimuth: 0, elevation: 30 * .pi / 180)
        var s = Self.settings()
        s.lightRig = .studio
        s.ground = Ground(enabled: true, shadowOpacity: 0.75, contactShadow: 0.6)
        let g = try renderer.renderGBufferForTesting(model, camera: camera, previous: nil, settings: s,
                                                     width: Self.size, height: Self.size)
        let spot = SIMD3(b.max.x + 0.2 * b.radius, b.min.y, b.center.z)
        let p = try #require(camera.project(spot, aspect: 1))
        let x = Int(p.x * Float(Self.size)), y = Int((1 - p.y) * Float(Self.size))
        #expect(Self.at(g.color, x, y, 4).last! > 0.01)
        #expect(Self.at(g.diffuseAlbedo, x, y, 4).allSatisfy { abs($0 - 1) < 1e-6 })
        #expect(Self.at(g.normal, x, y, 4).allSatisfy { $0 == 0 })
        // The model itself still writes its albedo.
        #expect(abs(Self.at(g.diffuseAlbedo, Self.size / 2, Self.size / 2, 4).first! - 0.8) < 0.02)
    }

    // MARK: Markers and the environment background

    @Test(.enabled(if: gbufferGPU)) func markersAndTheEnvironmentBackgroundRun() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        var s = Self.settings(view: .lit, background: .environment(blur: 0.2))
        s.lightRig = .studio
        let top = SIMD3(asset.bounds.center.x, asset.bounds.max.y, asset.bounds.center.z)
        let markers = [Marker3D(position: top, normal: SIMD3(0, 1, 0), color: SIMD4(1, 0, 0, 1)),
                       Marker3D(position: asset.bounds.center, normal: SIMD3(0, 0, 1), color: SIMD4(0, 1, 0, 1))]
        let g = try renderer.renderGBufferForTesting(model, camera: camera, previous: camera, settings: s,
                                                     width: Self.size, height: Self.size, markers: markers)
        // The background: opaque colour, white diffuse, a unit normal facing the camera, no motion.
        #expect(Self.at(g.color, 2, 2, 4).last! > 0.99)
        #expect(Self.at(g.diffuseAlbedo, 2, 2, 4).allSatisfy { abs($0 - 1) < 1e-6 })
        let n = Self.at(g.normal, 2, 2, 4)
        #expect(abs(simd_length(SIMD3(n[n.startIndex], n[n.startIndex + 1], n[n.startIndex + 2])) - 1) < 0.01)
        let m = Self.at(g.motion, 2, 2, 2)
        #expect(simd_length(SIMD2(m[m.startIndex], m[m.startIndex + 1])) < 0.05)
        // A marker pixel carries its colour as diffuse albedo.
        var red = false
        for p in 0..<Self.size * Self.size {
            let d = g.diffuseAlbedo[p * 4..<p * 4 + 3]
            if d[d.startIndex] > 0.99 && d[d.startIndex + 1] < 0.01 && d[d.startIndex + 2] < 0.01 { red = true }
        }
        #expect(red)
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
