import Metal
@testable import MetalSprockets
import Testing

@MainActor
@Suite("Pipeline store", .requiresMetal4)
struct PipelineStoreTests {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct VertexIn { float2 position [[attribute(0)]]; };
    [[vertex]] float4 vertex_main(const VertexIn in [[stage_in]]) { return float4(in.position, 0, 1); }
    [[fragment]] float4 fragment_main(constant float4 &color [[buffer(0)]]) { return color; }
    """

    private func triangle(device: any MTLDevice, library: any MTLLibrary) throws -> some Element {
        let vertex = try VertexShader(library: library, name: "vertex_main")
        let fragment = try FragmentShader(library: library, name: "fragment_main")
        let vertices: [SIMD2<Float>] = [[0, 0.75], [-0.75, -0.75], [0.75, -0.75]]
        let buffer = try #require(device.makeBuffer(bytes: vertices, length: MemoryLayout<SIMD2<Float>>.stride * 3, options: .storageModeShared))
        return try RenderPipeline(vertexShader: vertex, fragmentShader: fragment) {
            Draw { $0.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3) }
                .parameter("color", value: SIMD4<Float>(1, 0, 0, 1))
        }
        .vertexDescriptor(vertex.inferredVertexDescriptor())
        .vertexBuffer(buffer, index: 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `prepared pipelines are not compiled again by the first frame`() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: Self.source, options: nil)
        let store = try PipelineStore(device: device)
        let content = try triangle(device: device, library: library)
        try await store.prepare(try RenderPass { content }, colorPixelFormats: [.bgra8Unorm_srgb], depthPixelFormat: .depth32Float)
        let prepared = store.withCache(\.compilationCount)
        #expect(prepared > 0)

        let renderer = try TestOffscreenRenderer(size: CGSize(width: 8, height: 8), device: device, pipelineStore: store)
        _ = try await renderer.render(try triangle(device: device, library: library))
        #expect(store.withCache(\.compilationCount) == prepared)
    }

    @Test(.timeLimit(.minutes(1)))
    func `prepared pipelines stay cached until removeAll`() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try await device.makeLibrary(source: Self.source, options: nil)
        let store = try PipelineStore(device: device)
        let content = try triangle(device: device, library: library)
        try await store.prepare(try RenderPass { content }, colorPixelFormats: [.bgra8Unorm_srgb])
        #expect(store.withCache(\.livePipelineCount) == 1)
        store.removeAll()
        #expect(store.withCache(\.livePipelineCount) == 0)
    }

    @Test
    func `prepare runs setup closures`() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let store = try PipelineStore(device: device)
        final class Flag { var value = false }
        let flag = Flag()
        try await store.prepare(EmptyElement().onSetupEnter { _ in flag.value = true }, colorPixelFormats: [.bgra8Unorm])
        #expect(flag.value)
    }

    @Test
    func `a cancelled prepare throws`() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let store = try PipelineStore(device: device)
        let task = Task { @MainActor in
            try await store.prepare(EmptyElement(), colorPixelFormats: [.bgra8Unorm])
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
