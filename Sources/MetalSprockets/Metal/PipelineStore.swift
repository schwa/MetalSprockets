import Foundation
import Metal
import MetalSprocketsSupport

/// A cache of compiled render, mesh and compute pipelines for one device, shared by the views and roots given it.
///
/// Every `RenderView`, ``Runner`` and offscreen renderer compiles its pipelines the first time it encodes an element
/// tree that uses them. That first frame can hitch. Give the views and roots one store, and call
/// ``prepare(_:colorPixelFormats:depthPixelFormat:stencilPixelFormat:sampleCount:)`` ahead of time to compile the
/// pipelines a tree will use:
///
/// ```swift
/// let store = try PipelineStore(device: device)
/// try await store.prepare(MyScene(), colorPixelFormats: [.bgra8Unorm_srgb], depthPixelFormat: .depth32Float)
///
/// RenderView { _, _ in MyScene() }
///     .pipelineStore(store)
/// ```
///
/// ## Lifetime
///
/// Pipelines compiled by `prepare` stay cached until ``removeAll()`` or until the store is released. Pipelines compiled
/// while rendering are released a few frames after no view uses them.
///
/// ## Threading
///
/// `PipelineStore` is `Sendable`. Views that share it compile one at a time.
public final class PipelineStore: @unchecked Sendable {
    public let device: any MTLDevice
    // Recursive: `prepare` holds no lock itself, but setup code can reach the store again through the context.
    private let lock = NSRecursiveLock()
    private let cache: PipelineCache
    private var pinned: [AnyObject] = []

    public init(device: any MTLDevice) throws {
        self.device = device
        cache = try PipelineCache(device: device)
    }

    /// Compiles the pipelines that `content` would use when rendered into attachments with these formats, without
    /// encoding a frame.
    ///
    /// This runs the setup phase of `content`, including its setup closures, against a private render target. Wrap
    /// `content` in a `RenderPass` as you would to render it. Cancel the calling task to stop before setup starts.
    nonisolated(nonsending) public func prepare(_ content: some Element, colorPixelFormats: [MTLPixelFormat], depthPixelFormat: MTLPixelFormat = .invalid, stencilPixelFormat: MTLPixelFormat = .invalid, sampleCount: Int = 1) async throws {
        // Gives a task cancelled right after it started a chance to stop before any compile.
        await Task.yield()
        try Task.checkCancellation()
        let context = try MetalContext(device: device, maximumInFlightSubmissions: 1, shaderLogging: nil, pipelineStore: self)
        context.pipelines.pinsPipelines = true
        let descriptor = try makeRenderPassDescriptor(colorPixelFormats: colorPixelFormats, depthPixelFormat: depthPixelFormat, stencilPixelFormat: stencilPixelFormat, sampleCount: sampleCount)
        let system = System()
        try system.update(root: PrepareRoot(content: content, context: context, renderPassDescriptor: descriptor))
        try Task.checkCancellation()
        try system.withReadingContext {
            try system.processSetup()
        }
    }

    /// Releases the pipelines kept by ``prepare(_:colorPixelFormats:depthPixelFormat:stencilPixelFormat:sampleCount:)``.
    /// Pipelines that views still use stay alive while they use them.
    public func removeAll() {
        lock.withLock { pinned.removeAll() }
    }

    func withCache<Result>(_ body: (PipelineCache) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(cache) }
    }

    /// Runs `body` and returns its result with the cache entries it used.
    func leasing<Result>(pin: Bool, _ body: (PipelineCache) throws -> Result) throws -> (Result, [AnyObject]) {
        try lock.withLock {
            let result: Result
            do {
                result = try body(cache)
            } catch {
                _ = cache.takeLeases()
                throw error
            }
            let leases = cache.takeLeases()
            if pin {
                pinned += leases
            }
            return (result, leases)
        }
    }

    private func makeRenderPassDescriptor(colorPixelFormats: [MTLPixelFormat], depthPixelFormat: MTLPixelFormat, stencilPixelFormat: MTLPixelFormat, sampleCount: Int) throws -> MTL4RenderPassDescriptor {
        guard sampleCount >= 1, device.supportsTextureSampleCount(sampleCount) else {
            throw MetalSprocketsError.deviceCababilityFailure("Device '\(device.name)' does not support \(sampleCount) samples per pixel.")
        }
        // Pipelines read only the formats and sample count of the attachments, so 1x1 textures stand in for them.
        func makeTexture(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1, height: 1, mipmapped: false)
            textureDescriptor.usage = .renderTarget
            textureDescriptor.storageMode = .private
            if sampleCount > 1 {
                textureDescriptor.textureType = .type2DMultisample
                textureDescriptor.sampleCount = sampleCount
            }
            return try device.makeTexture(descriptor: textureDescriptor).orThrow(.resourceCreationFailure("Failed to create a \(format) texture to prepare pipelines"))
        }
        let descriptor = MTL4RenderPassDescriptor()
        for (index, format) in colorPixelFormats.enumerated() {
            descriptor.colorAttachments[index].texture = try makeTexture(format)
        }
        let depth = depthPixelFormat == .invalid ? nil : try makeTexture(depthPixelFormat)
        descriptor.depthAttachment.texture = depth
        if stencilPixelFormat != .invalid {
            descriptor.stencilAttachment.texture = stencilPixelFormat == depthPixelFormat ? depth : try makeTexture(stencilPixelFormat)
        }
        return descriptor
    }
}

/// One context's view of its ``PipelineStore``. Entries this context used in this and the previous frame stay cached
/// even with no node holding them, so a pipeline that briefly leaves the tree, or moves in it, is not recompiled.
internal final class ContextPipelines {
    let store: PipelineStore
    /// Set by `prepare`: the store keeps every pipeline this context compiles.
    var pinsPipelines = false
    private var usedThisFrame: [AnyObject] = []
    private var usedLastFrame: [AnyObject] = []

    init(store: PipelineStore) {
        self.store = store
    }

    var compiler: any MTL4Compiler { store.withCache(\.compiler) }
    var compilationCount: Int { store.withCache(\.compilationCount) }
    var livePipelineCount: Int { store.withCache(\.livePipelineCount) }

    /// Ends the keep-alive window of the entries used in the previous frame.
    func endFrame() {
        usedLastFrame = usedThisFrame
        usedThisFrame.removeAll(keepingCapacity: true)
    }

    func renderPipeline(_ configuration: RenderPipelineConfiguration) throws -> PipelineCache.RenderPipeline {
        try leasing { try $0.renderPipeline(configuration) }
    }

    func meshRenderPipeline(_ configuration: MeshRenderPipelineConfiguration) throws -> PipelineCache.RenderPipeline {
        try leasing { try $0.meshRenderPipeline(configuration) }
    }

    func computePipeline(kernel: ComputeKernel, linkedFunctions: [VisibleFunction] = [], label: String? = nil) throws -> PipelineCache.ComputePipeline {
        try leasing { try $0.computePipeline(kernel: kernel, linkedFunctions: linkedFunctions, label: label) }
    }

    private func leasing<Result>(_ body: (PipelineCache) throws -> Result) throws -> Result {
        let (result, leases) = try store.leasing(pin: pinsPipelines, body)
        usedThisFrame += leases
        return result
    }
}

/// Publishes the plumbing `prepare` gives setup: the context, device, queue and render target.
private struct PrepareRoot<Content: Element>: Element, BodylessElement, FramePlumbingElement {
    var content: Content
    var context: MetalContext
    var renderPassDescriptor: MTL4RenderPassDescriptor

    func visitChildrenBodyless(_ visit: (any Element) throws -> Void) throws {
        try visit(content)
    }

    func configureNodeBodyless(_ node: Node) throws {
        node.environmentValues.metalContext = context
        node.environmentValues.commandQueue = context.commandQueue
        node.environmentValues.device = context.device
        node.environmentValues.renderPassDescriptor = renderPassDescriptor
    }

    nonisolated func requiresSetup(comparedTo old: Self) -> Bool { false }
}
