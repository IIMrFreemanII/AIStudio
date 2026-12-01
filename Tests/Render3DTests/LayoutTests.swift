import Testing
@testable import Render3D

/// The structs shared with the shader have fixed sizes (Shaders/Basic.metal static_asserts the same numbers).
struct LayoutTests {
    @Test func gpuStructSizesAreFixed() {
        #expect(MemoryLayout<Float3>.size == 12 && MemoryLayout<Float3>.stride == 12)
        #expect(MemoryLayout<VertexAttributes>.size == 48 && MemoryLayout<VertexAttributes>.stride == 48)
        #expect(MemoryLayout<FrameUniforms>.size == 112 && MemoryLayout<FrameUniforms>.stride == 112)
        #expect(MemoryLayout<MaterialGPU>.size == 96 && MemoryLayout<MaterialGPU>.stride == 96)
        #expect(MemoryLayout<DrawGPU>.size == 8 && MemoryLayout<DrawGPU>.stride == 8)
    }

    @Test func fieldOffsetsMatchTheShader() {
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.normal) == 16)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.color) == 28)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.uv0) == 32)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.uv1) == 40)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.baseColorTexture) == 64)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.baseColorSampler) == 72)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.flags) == 80)
    }

    @Test func colourPacksRedInTheLowByte() {
        #expect(GPUModel.packUnorm8(SIMD4(1, 0, 0, 0)) == 0x0000_00FF)
        #expect(GPUModel.packUnorm8(SIMD4(0, 0, 0, 1)) == 0xFF00_0000)
        #expect(GPUModel.packUnorm8(SIMD4(2, -1, 0.5, 1)) == 0xFF80_00FF)
    }
}
