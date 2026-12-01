import CoreGraphics
import Foundation
import Testing
@testable import Render3D

/// The loader and the GPU together: the app's own GLB (a textured cube from the server's writer) loads, uploads and
/// renders, with its texture's red and blue halves showing.
struct IntegrationTests {
    @Test(.enabled(if: RenderDevice.shared != nil)) func theFixtureCubeRenders() throws {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(asset, device: device)
        let image = try OffscreenRenderer(device: device)
            // PBR: a transparent background (the corner check) and no tone mapping; the textured cube is lit by
            // the bundled studio environment.
            .render(model, camera: .framing(asset.bounds), width: 128, height: 128,
                    settings: PBRKit.settings(), environment: try EnvironmentMap.bundled(.studio, device: device))
        let data = try #require(image.dataProvider?.data) as Data
        var covered = 0, reddish = 0, bluish = 0
        for i in stride(from: 0, to: data.count, by: 4) where data[i + 3] == 255 {
            covered += 1
            let r = Int(data[i]), b = Int(data[i + 2])
            if r > b + 40 { reddish += 1 } else if b > r + 40 { bluish += 1 }
        }
        // The cube fills a good part of the frame and both colours of its texture are visible.
        #expect(covered > 128 * 128 / 6, "covered \(covered)")
        #expect(reddish > covered / 10 && bluish > covered / 10, "red \(reddish), blue \(bluish) of \(covered)")
        // Nothing at the corners: the framing leaves a margin.
        #expect(data[3] == 0 && data[data.count - 1] == 0)
    }
}
