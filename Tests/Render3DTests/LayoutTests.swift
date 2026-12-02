import Testing
@testable import Render3D

/// The structs shared with the shader have fixed sizes (Shaders/PBR.metal and Tonemap.metal static_assert the same
/// numbers).
struct LayoutTests {
    @Test func gpuStructSizesAreFixed() {
        #expect(MemoryLayout<Float3>.size == 12 && MemoryLayout<Float3>.stride == 12)
        #expect(MemoryLayout<VertexAttributes>.size == 48 && MemoryLayout<VertexAttributes>.stride == 48)
        // PBR: the frame uniforms (512), the 464-byte material with its 14 slots, the 24-byte slot and 48-byte
        // transform row.
        #expect(MemoryLayout<FrameUniforms>.size == 512 && MemoryLayout<FrameUniforms>.stride == 512)
        #expect(MemoryLayout<MaterialGPU>.size == 464 && MemoryLayout<MaterialGPU>.stride == 464)
        #expect(MemoryLayout<TextureSlotGPU>.size == 24 && MemoryLayout<TextureSlotGPU>.stride == 24)
        #expect(MemoryLayout<TextureTransformGPU>.size == 48 && MemoryLayout<TextureTransformGPU>.stride == 48)
        #expect(MemoryLayout<MaterialSlots>.size == 14 * 24)
        #expect(MemoryLayout<DrawGPU>.size == 16 && MemoryLayout<DrawGPU>.stride == 16)
        // Markers: the 32-byte instance row (centre, radius, colour).
        #expect(MemoryLayout<MarkerGPU>.size == 32 && MemoryLayout<MarkerGPU>.stride == 32)
    }

    @Test func fieldOffsetsMatchTheShader() {
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.normal) == 16)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.color) == 28)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.uv0) == 32)
        #expect(MemoryLayout<VertexAttributes>.offset(of: \.uv1) == 40)
        // PBR: offsets the shader's static_asserts also pin.
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.metallic) == 80)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.clearcoat) == 112)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.flags) == 120)
        #expect(MemoryLayout<MaterialGPU>.offset(of: \.slots) == 128)
        #expect(MemoryLayout<TextureSlotGPU>.offset(of: \.sampler) == 8)
        #expect(MemoryLayout<TextureSlotGPU>.offset(of: \.transform) == 16)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.inverseViewProjection) == 64)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.cameraPosition) == 128)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.exposure) == 144)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.specularMipCount) == 160)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.backgroundColor) == 176)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.specularCube) == 192)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.tonemap) == 216)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.previousViewProjection) == 368)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.unjitteredViewProjection) == 432)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.jitterAndSize) == 496)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.sh) == 224)
        #expect(MemoryLayout<MarkerGPU>.offset(of: \.radius) == 12)
        #expect(MemoryLayout<MarkerGPU>.offset(of: \.color) == 16)
    }

    @Test func colourPacksRedInTheLowByte() {
        #expect(GPUModel.packUnorm8(SIMD4(1, 0, 0, 0)) == 0x0000_00FF)
        #expect(GPUModel.packUnorm8(SIMD4(0, 0, 0, 1)) == 0xFF00_0000)
        #expect(GPUModel.packUnorm8(SIMD4(2, -1, 0.5, 1)) == 0xFF80_00FF)
    }

    @Test func perFrameSlotsAreAMultipleOf256() {
        #expect(SceneEncoder.uniformSlot == 512 && SceneEncoder.uniformSlot % 256 == 0)
        #expect(SceneEncoder.uniformSlot >= MemoryLayout<FrameUniforms>.stride)
    }

    @Test func slotPresenceBitsAndSRGBSlots() {
        #expect(MaterialGPU.slotPresent(0) == 1 << 16 && MaterialGPU.slotPresent(13) == 1 << 29)
        #expect((0..<MaterialSlot.count).filter(MaterialSlot.isSRGB) == [0, 4, 10, 13])
    }
}
