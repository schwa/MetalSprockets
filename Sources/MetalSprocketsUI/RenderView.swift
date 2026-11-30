import Metal
import MetalSprockets
import MetalSprocketsSupport
import MetalSupport
import Observation
internal import os
import QuartzCore
import SwiftUI
import Synchronization

public extension EnvironmentValues {
    @Entry
    var device: MTLDevice?

    /// A Metal 4 queue for ``RenderView`` to submit to. Defaults to a queue the view creates.
    @Entry
    var commandQueue: (any MTL4CommandQueue)?

    @Entry
    internal var drawableSizeChange: CallbackBox<CGSize>?

    @Entry
    internal var frameTimingChange: CallbackBox<FrameTimingStatistics>?

    @Entry
    var shaderStore: ShaderStore?

    @Entry
    var pipelineStore: PipelineStore?

    @Entry
    internal var renderViewCapture: RenderViewCaptureConfiguration?

    @Entry
    internal var metalShaderLogging: ShaderLogging?

    // Three-state on purpose: nil means "not specified", so the process environment decides. See #269.
    // swiftlint:disable discouraged_optional_boolean
    @Entry
    internal var renderViewLogFrame: Bool?

    @Entry
    internal var renderViewFatalErrorOnError: Bool?
    // swiftlint:enable discouraged_optional_boolean
}

// MARK: - RenderViewDiagnostics

/// Resolved per-frame diagnostics settings for a ``RenderView``.
///
/// There used to be two independent sources of truth here: SwiftUI environment values for the Metal view
/// settings, and direct `SystemEnvironment` (that is, `ProcessInfo`) reads for the debugging flags. Now both go
/// through the SwiftUI environment, and the process environment supplies the defaults. Thus a view can turn on
/// frame logging for one `RenderView`, without a variable for the whole process. See #269.
internal struct RenderViewDiagnostics: Equatable {
    var logFrame: Bool
    var fatalErrorOnError: Bool

    init(logFrame: Bool, fatalErrorOnError: Bool) {
        self.logFrame = logFrame
        self.fatalErrorOnError = fatalErrorOnError
    }

    /// Resolves the settings, preferring explicit SwiftUI environment values over the process environment.
    init(environment: EnvironmentValues, systemEnvironment: SystemEnvironment = .current) {
        self.logFrame = environment.renderViewLogFrame ?? systemEnvironment.renderViewLogFrameEnabled
        self.fatalErrorOnError = environment.renderViewFatalErrorOnError ?? systemEnvironment.fatalErrorOnThrow
    }
}

public extension View {
    /// Logs a per-frame timing breakdown for descendant ``RenderView``s.
    ///
    /// The default comes from the `MS_RENDERVIEW_LOG_FRAME` environment variable. This modifier overrides it.
    func renderViewLogFrame(_ enabled: Bool = true) -> some View {
        environment(\.renderViewLogFrame, enabled)
    }

    /// Turns errors thrown while drawing into a `fatalError` for descendant ``RenderView``s.
    ///
    /// The default comes from the `MS_FATALERROR_ON_THROW` environment variable. This modifier overrides it.
    func renderViewFatalErrorOnError(_ enabled: Bool = true) -> some View {
        environment(\.renderViewFatalErrorOnError, enabled)
    }

    /// Sets where shader `os_log` messages from descendant ``RenderView``s go.
    ///
    /// Defaults to `ShaderLogging.processDefault` (the `MS_METAL_LOGGING` environment variable).
    /// It takes effect when a view first renders. After that, the view keeps its first setting.
    func metalShaderLogging(_ logging: ShaderLogging) -> some View {
        environment(\.metalShaderLogging, logging)
    }
}

public extension View {
    /// Attaches a `ShaderStore` to descendant ``RenderView``s.
    ///
    /// When multiple `RenderView`s share the same store, they share compiled
    /// Metal libraries and specialized functions. The store also outlives any
    /// individual `RenderView`, so shaders survive view teardown/rebuild.
    ///
    /// ```swift
    /// @State var store = ShaderStore()
    ///
    /// var body: some View {
    ///     HStack {
    ///         RenderView { ... }
    ///         RenderView { ... }
    ///     }
    ///     .shaderStore(store)
    /// }
    /// ```
    ///
    /// If no store is attached, each ``RenderView`` creates a private one
    /// scoped to its own lifetime.
    func shaderStore(_ store: ShaderStore) -> some View {
        environment(\.shaderStore, store)
    }

    /// Shares a ``PipelineStore`` with every ``RenderView`` in this view's subtree, so they share compiled pipelines,
    /// including pipelines compiled ahead of time with ``PipelineStore/prepare(_:colorPixelFormats:depthPixelFormat:stencilPixelFormat:sampleCount:)``.
    /// The store must be on the view's device. It is read when the view renders its first frame.
    func pipelineStore(_ store: PipelineStore) -> some View {
        environment(\.pipelineStore, store)
    }
}

// MARK: - RenderViewCaptureConfiguration

internal struct RenderViewCaptureConfiguration: Equatable {
    var enabled: Bool
    var target: CaptureTarget
    var destination: MTLCaptureDestination
    var outputURL: URL?
    var frames: Int?
    // Bumped to re-arm a capture without changing other fields (used by `captureHotKeys`).
    var generation: Int = 0
}

public extension View {
    /// Wraps each rendered frame in an `MTLCaptureManager` GPU frame capture scope.
    ///
    /// Mirrors `Element.capture(_:target:destination:)` but applies
    /// to everything rendered inside a ``RenderView``. When `frames` is `nil`, a capture starts
    /// and stops for every frame while the modifier is enabled. Thus `MTLCaptureDestination.developerTools` (Xcode)
    /// is better. Turn the modifier off when you have the capture that you need.
    ///
    /// When `frames` is set, one capture records that many consecutive frames, then the modifier does nothing
    /// until its configuration changes. To capture again, toggle `enabled` or change another argument.
    ///
    /// ```swift
    /// RenderView { context, size in
    ///     // ...
    /// }
    /// .capture(shouldCapture)
    /// ```
    ///
    /// - Parameters:
    ///   - enabled: When `false`, the modifier is a no-op. Defaults to `true`.
    ///   - target: Whether to capture all work on the device or only on the
    ///     current command queue. Defaults to `CaptureTarget.device`.
    ///   - destination: The capture destination. Defaults to `.developerTools`.
    ///   - outputURL: Where to write the `.gputrace` file. Required for
    ///     `.gpuTraceDocument`, ignored otherwise.
    ///   - frames: The number of consecutive frames in one capture. `nil` captures every frame separately.
    func capture(
        _ enabled: Bool = true,
        frames: Int? = nil,
        target: CaptureTarget = .device,
        destination: MTLCaptureDestination = .developerTools,
        outputURL: URL? = nil
    ) -> some View {
        precondition(frames.map { $0 > 0 } ?? true, "`frames` must be positive.")
        return environment(\.renderViewCapture, RenderViewCaptureConfiguration(enabled: enabled, target: target, destination: destination, outputURL: outputURL, frames: frames))
    }
}

// MARK: - Callback plumbing

/// Identity-stable holder for a callback passed down the SwiftUI environment.
///
/// A closure in an `@Entry` cannot be compared. Thus SwiftUI sees a changed environment value on every update, and
/// invalidates every reader. Each modifier instance makes one box (`@State`). The box keeps the identity of the
/// environment value stable, and thus its equality, while the contents of the box change.
/// See #380.
@MainActor
internal final class CallbackBox<Value>: Equatable {
    var action: ((Value) -> Void)?

    func callAsFunction(_ value: Value) {
        action?(value)
    }

    nonisolated static func == (lhs: CallbackBox<Value>, rhs: CallbackBox<Value>) -> Bool {
        lhs === rhs
    }
}

/// Publishes `action` into the environment through an identity-stable ``CallbackBox``.
internal struct CallbackModifier<Value>: ViewModifier {
    var keyPath: WritableKeyPath<EnvironmentValues, CallbackBox<Value>?>
    var action: (Value) -> Void

    @State
    private var box = CallbackBox<Value>()

    func body(content: Content) -> some View {
        // Refreshing the box in place is deliberate: the box is not observable, so this does not invalidate anything,
        // and the environment value stays equal across updates.
        box.action = action
        return content.environment(keyPath, box)
    }
}

public extension View {
    func onDrawableSizeChange(perform action: @escaping (CGSize) -> Void) -> some View {
        modifier(CallbackModifier(keyPath: \.drawableSizeChange, action: action))
    }

    /// Registers a callback that is called every frame with the latest frame timing statistics.
    ///
    /// Use this to feed a ``FrameTimingView`` or log frame performance data.
    ///
    /// ```swift
    /// @State var statistics: FrameTimingStatistics?
    ///
    /// RenderView { context, size in
    ///     // ...
    /// }
    /// .onFrameTimingChange { statistics = $0 }
    /// ```
    func onFrameTimingChange(perform action: @escaping (FrameTimingStatistics) -> Void) -> some View {
        modifier(CallbackModifier(keyPath: \.frameTimingChange, action: action))
    }
}

// MARK: - RenderView

/// A SwiftUI view that hosts Metal rendering using MetalSprockets elements.
///
/// `RenderView` bridges SwiftUI and Metal, calling your content closure every frame
/// to build and execute the render graph.
///
/// ## Overview
///
/// Create a `RenderView` and return elements from the content closure:
///
/// ```swift
/// struct ContentView: View {
///     var body: some View {
///         RenderView { context, size in
///             try RenderPass {
///                 try RenderPipeline(vertexShader: vs, fragmentShader: fs) {
///                     Draw { encoder in
///                         // Issue draw commands
///                     }
///                 }
///             }
///         }
///     }
/// }
/// ```
///
/// ## Context and Size
///
/// The content closure receives two parameters:
/// - `context`: Frame timing information via `context.frameUniforms`
/// - `size`: The current drawable size in pixels
///
/// ```swift
/// RenderView { context, size in
///     let time = context.frameUniforms.time
///     let aspect = Float(size.width / size.height)
///     // Use time and aspect for animations and projections
/// }
/// ```
///
/// ## Configuration
///
/// Use view modifiers to configure Metal settings:
///
/// ```swift
/// RenderView { context, size in
///     // ...
/// }
/// .metalDepthStencilPixelFormat(.depth32Float)
/// .metalColorPixelFormat(.bgra8Unorm_srgb)
/// ```
///
/// ## See Also
///
/// - ``RenderViewContext``
/// - ``FrameUniforms``
public struct RenderView <Content>: View where Content: Element {
    var content: (RenderViewContext, CGSize) throws -> Content
    var colorPixelFormat: MTLPixelFormat?
    var depthStencilPixelFormat: MTLPixelFormat?
    var sampleCount: Int?
    var residency: ResidencyConfiguration
    var maximumInFlightSubmissions: Int
    var threading: RenderViewThreading = .main

    @Environment(\.device)
    var device

    @Environment(\.commandQueue)
    var commandQueue

    /// Creates a render view with the specified content.
    ///
    /// - Parameters:
    ///   - colorPixelFormat: The pixel format of the color render target. When `nil` (the default) the
    ///     value from the environment (``SwiftUICore/View/metalColorPixelFormat(_:)``) is used, falling back
    ///     to `.bgra8Unorm`.
    ///   - depthStencilPixelFormat: The pixel format of the depth/stencil render target. Required for
    ///     depth testing. When `nil` (the default) the environment value is used.
    ///   - sampleCount: The number of samples used for MSAA. When `nil` (the default) the environment
    ///     value is used.
    ///   - residency: How resources are made resident for each submission.
    ///   - maximumInFlightSubmissions: A positive limit. Frames are skipped at the limit, without blocking the UI.
    ///   - content: A closure that returns the elements to render each frame.
    ///     Receives the render context and drawable size as parameters.
    ///
    /// Values that you pass here take precedence over the equivalent environment modifiers. Thus an ancestor
    /// view cannot break a `RenderView` that needs a specific format.
    public init(
        colorPixelFormat: MTLPixelFormat? = nil,
        depthStencilPixelFormat: MTLPixelFormat? = nil,
        sampleCount: Int? = nil,
        residency: ResidencyConfiguration = ResidencyConfiguration(),
        maximumInFlightSubmissions: Int = 3,
        @ElementBuilder content: @escaping (RenderViewContext, CGSize) throws -> Content
    ) {
        self.content = content
        self.colorPixelFormat = colorPixelFormat
        self.depthStencilPixelFormat = depthStencilPixelFormat
        self.sampleCount = sampleCount
        self.residency = residency
        self.maximumInFlightSubmissions = maximumInFlightSubmissions
    }

    /// Creates a render view that renders on the thread `threading` selects.
    ///
    /// With ``RenderViewThreading/renderThread``, `content` runs on the view's render thread, so it must not touch
    /// main-actor state. Pass it a `Sendable` snapshot instead. Reads of `@Observable` models inside `content` do not
    /// cause redraws. The threading mode is fixed when the view is first created.
    public init(
        threading: RenderViewThreading,
        colorPixelFormat: MTLPixelFormat? = nil,
        depthStencilPixelFormat: MTLPixelFormat? = nil,
        sampleCount: Int? = nil,
        residency: ResidencyConfiguration = ResidencyConfiguration(),
        maximumInFlightSubmissions: Int = 3,
        @ElementBuilder content: @escaping @Sendable (RenderViewContext, CGSize) throws -> Content
    ) {
        self.init(colorPixelFormat: colorPixelFormat, depthStencilPixelFormat: depthStencilPixelFormat, sampleCount: sampleCount, residency: residency, maximumInFlightSubmissions: maximumInFlightSubmissions, content: content)
        self.threading = threading
    }

    public var body: some View {
        // Device and command queue are resolved lazily inside MetalHostView's update
        // closure rather than here: creating them during body evaluation can happen while
        // a draw callback is in flight, which Metal warns about (#344).
        MetalHostView(
            device: device,
            commandQueue: commandQueue,
            residency: residency,
            maximumInFlightSubmissions: maximumInFlightSubmissions,
            threading: threading,
            overrides: MetalLayerViewOverrides(
                colorPixelFormat: colorPixelFormat,
                depthStencilPixelFormat: depthStencilPixelFormat,
                sampleCount: sampleCount
            ),
            content: content
        )
    }
}

/// Where a ``RenderView`` builds, encodes and commits its frames.
public enum RenderViewThreading: Sendable, Equatable {
    /// The main thread. The content closure can use main-actor state.
    case main
    /// A dedicated thread for each view, so busy frames do not delay the main thread.
    case renderThread
}

/// Per-``RenderView`` configuration that wins over the equivalent SwiftUI environment values.
internal struct MetalLayerViewOverrides: Equatable {
    var colorPixelFormat: MTLPixelFormat?
    var depthStencilPixelFormat: MTLPixelFormat?
    var sampleCount: Int?

    /// Returns `environment` with each non-`nil` override applied.
    func applied(to environment: EnvironmentValues) -> EnvironmentValues {
        var environment = environment
        if let colorPixelFormat {
            environment.metalColorPixelFormat = colorPixelFormat
        }
        if let depthStencilPixelFormat {
            environment.metalDepthStencilPixelFormat = depthStencilPixelFormat
        }
        if let sampleCount {
            environment.metalSampleCount = sampleCount
        }
        return environment
    }
}

internal struct MetalHostView <Content>: View where Content: Element {
    var device: MTLDevice?
    var commandQueue: (any MTL4CommandQueue)?
    var residency: ResidencyConfiguration
    var maximumInFlightSubmissions: Int
    var threading: RenderViewThreading
    var overrides: MetalLayerViewOverrides
    var content: (RenderViewContext, CGSize) throws -> Content

    @Environment(\.self)
    private var environment

    @Environment(\.drawableSizeChange)
    private var drawableSizeChange

    @Environment(\.frameTimingChange)
    private var frameTimingChange

    @Environment(\.shaderStore)
    private var shaderStore

    @Environment(\.pipelineStore)
    private var pipelineStore

    @Environment(\.renderViewCapture)
    private var captureConfiguration

    @Environment(\.metalShaderLogging)
    private var shaderLogging

    /// Holder so we can lazily create the viewModel on first `update` without
    /// re-allocating per body eval. The box itself is allocated per body (cheap
    /// empty class), SwiftUI keeps the first, and the real viewModel is created
    /// at most once per live RenderView identity.
    @State
    private var viewModelBox = ViewModelBox<Content>()

    init(device: MTLDevice?, commandQueue: (any MTL4CommandQueue)?, residency: ResidencyConfiguration, maximumInFlightSubmissions: Int, threading: RenderViewThreading = .main, overrides: MetalLayerViewOverrides = MetalLayerViewOverrides(), @ElementBuilder content: @escaping (RenderViewContext, CGSize) throws -> Content) {
        self.device = device
        self.commandQueue = commandQueue
        self.residency = residency
        self.maximumInFlightSubmissions = maximumInFlightSubmissions
        self.threading = threading
        self.overrides = overrides
        self.content = content
    }

    var body: some View {
        PlatformAdaptorView<MetalLayerView> {
            let view = MetalLayerView()
            if threading == .renderThread {
                view.renderThread = RenderThread()
            }
            return view
        }
        update: { view in
            // One SwiftUI update is applied as a unit, so a render-thread frame sees all of it or none of it (#571).
            view.surface.atomically {
                update(view)
            }
        }
        dismantle: { view in
            // Stop the display link and drop the delegate before SwiftUI releases the representable, so no draw
            // callback can arrive after the view model is gone. See #301. With a render thread, the view model is
            // handed to the thread so it is drained and released there (#566).
            view.tearDown(releasing: viewModelBox.value)
            viewModelBox.value = nil
        }
        .onDisappear {
            viewModelBox.value = nil
        }
    }

    private func update(_ view: MetalLayerView) {
        let device = viewModelBox.device(preferring: device)
        // Without Metal 4 the view renders nothing instead of trapping (#573). Apps check `supportsMetalSprockets`.
        guard device.supportsMetalSprockets, let commandQueue = viewModelBox.commandQueue(preferring: commandQueue, device: device) else {
            if !viewModelBox.reportedUnsupportedDevice {
                viewModelBox.reportedUnsupportedDevice = true
                logger?.error("RenderView: device '\(device.name)' does not support Metal 4. Nothing is rendered.")
            }
            view.delegate = nil
            return
        }
        let viewModel: RenderViewViewModel<Content>
        if let existing = viewModelBox.value {
            viewModel = existing
        } else {
            viewModel = RenderViewViewModel(device: device, commandQueue: commandQueue, rendersOffMainThread: view.renderThread != nil, content: content)
            viewModelBox.value = viewModel
        }
        if view.metalLayer.isOpaque {
            view.metalLayer.isOpaque = false
        }
        if view.device !== device {
            view.device = device
        }
        view.delegate = viewModel
        view.configure(from: overrides.applied(to: environment))
        viewModel.content = content
        viewModel.drawableSizeChange = drawableSizeChange.map { box in { box($0) } }
        viewModel.frameTimingChange = frameTimingChange.map { box in { box($0) } }
        if viewModel.captureConfiguration != captureConfiguration {
            logger?.info("RenderView: capture configuration changed to \(String(describing: captureConfiguration))")
        }
        viewModel.captureConfiguration = captureConfiguration
        viewModel.shaderLogging = shaderLogging ?? .processDefault
        viewModel.residency = residency
        viewModel.maximumInFlightSubmissions = maximumInFlightSubmissions
        viewModel.shaderStore = shaderStore
        viewModel.pipelineStore = pipelineStore
        viewModel.diagnostics = RenderViewDiagnostics(environment: environment)
        viewModel.depthStoreAction = environment.metalDepthStoreAction
        viewModel.requestFrame = { [weak view] in
            view?.requestFrame()
        }
        // In on-demand mode, a SwiftUI update means the inputs may have changed, so render a frame (#553).
        view.requestFrame()
    }
}

/// Cheap holder class for lazy viewModel, device and command queue creation in `MetalHostView`.
///
/// Internal rather than private so the caching behaviour that #337 depends on can be tested directly.
internal final class ViewModelBox<Content: Element> {
    var value: RenderViewViewModel<Content>?
    private var cachedDevice: MTLDevice?
    private var cachedCommandQueue: (any MTL4CommandQueue)?
    var reportedUnsupportedDevice = false

    func device(preferring provided: MTLDevice?) -> MTLDevice {
        if let provided {
            return provided
        }
        if let cachedDevice {
            return cachedDevice
        }
        let device = _MTLCreateSystemDefaultDevice()
        cachedDevice = device
        return device
    }

    func commandQueue(preferring provided: (any MTL4CommandQueue)?, device: MTLDevice) -> (any MTL4CommandQueue)? {
        if let provided {
            return provided
        }
        if let cachedCommandQueue {
            return cachedCommandQueue
        }
        guard let commandQueue = device.makeMTL4CommandQueue() else {
            return nil
        }
        cachedCommandQueue = commandQueue
        return commandQueue
    }
}

/// Drives a ``RenderView``'s frames. Frame state belongs to the frame thread: the main thread, or the view's render
/// thread (#560). The main thread writes ``Settings``, and each frame reads them under a lock.
internal final class RenderViewViewModel <Content>: NSObject, MetalLayerViewDelegate, @unchecked Sendable where Content: Element {
    struct Settings {
        var content: (RenderViewContext, CGSize) throws -> Content
        var shaderLogging: ShaderLogging = .processDefault
        var residency = ResidencyConfiguration()
        var maximumInFlightSubmissions = 3
        var drawableSizeChange: ((CGSize) -> Void)?
        var frameTimingChange: ((FrameTimingStatistics) -> Void)?
        var captureConfiguration: RenderViewCaptureConfiguration?
        var captureSequence: CaptureSequence?
        var shaderStore: ShaderStore?
        var pipelineStore: PipelineStore?
        var diagnostics = RenderViewDiagnostics(environment: EnvironmentValues())
        var depthStoreAction: MTLStoreAction?
        /// Asks the view for another frame. Called on the main thread.
        var requestFrame: (() -> Void)?
    }

    // Settings hold main-actor closures; with a render thread they are only called on the main thread.
    private struct UncheckedSettings: @unchecked Sendable {
        var value: Settings
    }

    let device: MTLDevice

    /// Fixed for the view model's lifetime: the Metal 4 context, and everything in flight, is bound to it.
    let commandQueue: any MTL4CommandQueue

    /// `true` when frames run on a render thread. Callbacks to the app then hop to the main thread.
    let rendersOffMainThread: Bool

    private let settingsStorage: Mutex<UncheckedSettings>
    private let lastErrorStorage = Mutex<(any Error)?>(nil)
    private let pendingFrameTiming = Mutex<FrameTimingStatistics?>(nil)

    var settings: Settings {
        settingsStorage.withLock { $0.value }
    }

    private func updateSettings(_ update: (inout Settings) -> Void) {
        settingsStorage.withLock { update(&$0.value) }
    }

    var content: (RenderViewContext, CGSize) throws -> Content {
        get { settings.content }
        set { updateSettings { $0.content = newValue } }
    }

    var lastError: (any Error)? {
        lastErrorStorage.withLock { $0 }
    }

    /// Lazily created on first use. See #337. A cheap `init` means that SwiftUI
    /// can make and discard RenderViewViewModel instances on each body update
    /// without the cost of a `FrameRenderer` (and its `System`).
    private var _frameRenderer: FrameRenderer?
    var frameRenderer: FrameRenderer {
        if let renderer = _frameRenderer {
            return renderer
        }
        let renderer = FrameRenderer()
        _frameRenderer = renderer
        return renderer
    }

    /// The Metal 4 context and element tree, created on the first frame (see #337).
    private var _runner: FrameRunner?
    func runner() throws -> FrameRunner {
        let settings = settings
        if let runner = _runner {
            try runner.setMaximumInFlightSubmissions(settings.maximumInFlightSubmissions)
            return runner
        }
        // The same configuration Runner and OffscreenRenderer take, filled from the view's modifiers (#483).
        let configuration = MetalContextConfiguration(device: device, commandQueue: commandQueue, shaderLogging: settings.shaderLogging, residency: settings.residency, maximumInFlightSubmissions: settings.maximumInFlightSubmissions, pipelineStore: settings.pipelineStore)
        let runner = try FrameRunner(configuration: configuration, system: frameRenderer.system)
        _runner = runner
        return runner
    }

    /// Applied when the first frame creates the runner. The log state belongs to the Metal 4 context.
    var shaderLogging: ShaderLogging {
        get { settings.shaderLogging }
        set { updateSettings { $0.shaderLogging = newValue } }
    }

    var residency: ResidencyConfiguration {
        get { settings.residency }
        set { updateSettings { $0.residency = newValue } }
    }

    private var attachmentResources: ResourceCollection?
    private var residentAttachments: [ObjectIdentifier: any MTLTexture] = [:]

    var maximumInFlightSubmissions: Int {
        get { settings.maximumInFlightSubmissions }
        set { updateSettings { $0.maximumInFlightSubmissions = newValue } }
    }

    /// Frames dropped at the in-flight limit, or because the drawable was already presented.
    var skippedFrameCount = 0

    private weak var lastPresentedDrawable: CAMetalDrawable?

    var drawableSizeChange: ((CGSize) -> Void)? {
        get { settings.drawableSizeChange }
        set { updateSettings { $0.drawableSizeChange = newValue } }
    }

    var frameTimingChange: ((FrameTimingStatistics) -> Void)? {
        get { settings.frameTimingChange }
        set { updateSettings { $0.frameTimingChange = newValue } }
    }

    var requestFrame: (() -> Void)? {
        get { settings.requestFrame }
        set { updateSettings { $0.requestFrame = newValue } }
    }

    var captureConfiguration: RenderViewCaptureConfiguration? {
        get { settings.captureConfiguration }
        set {
            updateSettings { settings in
                guard settings.captureConfiguration != newValue else {
                    return
                }
                settings.captureConfiguration = newValue
                settings.captureSequence = newValue.flatMap { configuration in
                    guard configuration.enabled, let frames = configuration.frames else {
                        return nil
                    }
                    return CaptureSequence(frameCount: frames)
                }
            }
        }
    }

    var captureSequence: CaptureSequence? {
        settings.captureSequence
    }

    /// Ambient shader store from the SwiftUI environment, if any. When `nil`,
    /// the view model uses its private ``fallbackShaderStore`` so that shaders
    /// compiled inside this RenderView die with it.
    var shaderStore: ShaderStore? {
        get { settings.shaderStore }
        set { updateSettings { $0.shaderStore = newValue } }
    }

    /// Applied when the first frame creates the runner.
    var pipelineStore: PipelineStore? {
        get { settings.pipelineStore }
        set { updateSettings { $0.pipelineStore = newValue } }
    }

    /// Lazily created private store used when no ``ShaderStore`` is provided in
    /// the SwiftUI environment. Lifetime is tied to this view model so shaders
    /// cached here are freed when the RenderView goes away.
    private let fallbackShaderStore = ShaderStore()

    var timingState = FrameTimingState()

    /// The zero-based index of the next frame to be produced.
    var frame: Int { timingState.frame }

    var currentDrawableSize: CGSize = .zero

    var frameTimingTracker = FrameTimingTracker()

    var currentSampleCount: Int = 1

    /// Diagnostics settings resolved from the SwiftUI environment and the process environment (#269).
    var diagnostics: RenderViewDiagnostics {
        get { settings.diagnostics }
        set { updateSettings { $0.diagnostics = newValue } }
    }

    var depthStoreAction: MTLStoreAction? {
        get { settings.depthStoreAction }
        set { updateSettings { $0.depthStoreAction = newValue } }
    }

    init(device: MTLDevice, commandQueue: any MTL4CommandQueue, rendersOffMainThread: Bool = false, content: @escaping (RenderViewContext, CGSize) throws -> Content) {
        self.device = device
        self.commandQueue = commandQueue
        self.rendersOffMainThread = rendersOffMainThread
        self.settingsStorage = Mutex(UncheckedSettings(value: Settings(content: content)))
        super.init()
        RenderViewViewModelAllocationTracker.shared.recordAllocation()
    }

    func updateAttachmentResidency(for descriptor: MTL4RenderPassDescriptor, drawableTexture: any MTLTexture) throws -> ResourceCollection {
        let resources: ResourceCollection
        if let attachmentResources {
            resources = attachmentResources
        } else {
            resources = try ResourceCollection(device: device)
            attachmentResources = resources
        }
        var textures: [any MTLTexture] = []
        for index in 0..<8 {
            let attachment = descriptor.colorAttachments[index]
            textures.append(contentsOf: [attachment?.texture, attachment?.resolveTexture].compactMap(\.self))
        }
        textures.append(contentsOf: [descriptor.depthAttachment.texture, descriptor.depthAttachment.resolveTexture, descriptor.stencilAttachment.texture, descriptor.stencilAttachment.resolveTexture].compactMap(\.self))
        var current: [ObjectIdentifier: any MTLTexture] = [:]
        for texture in textures where texture !== drawableTexture && texture.storageMode != .memoryless {
            current[ObjectIdentifier(texture)] = texture
        }
        for (identifier, texture) in current where residentAttachments[identifier] == nil {
            if texture.label == nil {
                if texture === descriptor.depthAttachment.texture {
                    texture.label = "RenderView Depth"
                } else if texture === descriptor.stencilAttachment.texture {
                    texture.label = "RenderView Stencil"
                } else {
                    texture.label = "RenderView Color (\(texture.sampleCount)x)"
                }
            }
            try resources.register(texture)
        }
        for (identifier, texture) in residentAttachments where current[identifier] == nil {
            resources.unregister(texture)
        }
        residentAttachments = current
        return resources
    }

    @MainActor
    func metalLayerView(_ view: MetalLayerView, drawableSizeWillChange size: CGSize) {
        // With a render thread, frame state is not ours to touch; the next frame notices the new size and reports it.
        guard !rendersOffMainThread else {
            return
        }
        drawableSizeChange?(size)
        frameRenderer.invalidateSetup()
        self.currentDrawableSize = size
    }

    /// Runs `work` on the main thread: now if this is the main thread, otherwise asynchronously.
    private func onMainThread(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { work() }
        }
    }

    private func reportDrawableSize(_ size: CGSize, to callback: ((CGSize) -> Void)?) {
        guard let callback else {
            return
        }
        nonisolated(unsafe) let unchecked = callback
        onMainThread { unchecked(size) }
    }

    // Off the main thread, coalesces to the newest statistics so a slow main thread does not queue a backlog.
    private func reportFrameTiming(_ statistics: FrameTimingStatistics, to callback: ((FrameTimingStatistics) -> Void)?) {
        guard let callback else {
            return
        }
        guard rendersOffMainThread else {
            callback(statistics)
            return
        }
        let alreadyScheduled = pendingFrameTiming.withLock { pending in
            defer { pending = statistics }
            return pending != nil
        }
        guard !alreadyScheduled else {
            return
        }
        nonisolated(unsafe) let unchecked = callback
        onMainThread {
            let latest = self.pendingFrameTiming.withLock { pending in
                defer { pending = nil }
                return pending
            }
            if let latest {
                unchecked(latest)
            }
        }
    }

    /// Waits for in-flight frames, so their resources are released before the thread exits (#566).
    func finishRendering() {
        guard let runner = _runner else {
            return
        }
        do {
            try runner.drainBlocking(timeout: .seconds(1))
        } catch {
            logger?.error("RenderView: drain on teardown failed: \(error)")
        }
    }

    func render(on surface: MetalLayerSurface) {
        // Read together so content and surface configuration come from the same SwiftUI update (#571).
        let (settings, configuration) = surface.atomically { (self.settings, surface.configuration) }
        do {
            let currentFrame = timingState.frame
            let threadInfo = Thread.isMainThread ? "main thread" : "thread \(pthread_mach_thread_np(pthread_self()))"
            logger?.verbose?.info("Enter draw callback (frame #\(currentFrame), \(threadInfo))")
            defer {
                logger?.verbose?.info("Exit draw callback (frame #\(currentFrame))")
            }
            try frameSignposter.withIntervalSignpost("Frame", id: frameSignposter.makeSignpostID(), "frame \(currentFrame)") {
                let runner = try runner()
                // Skip at the configured in-flight limit rather than block the display callback.
                guard try runner.prepareFrame() else {
                    skippedFrameCount += 1
                    frameSignposter.emitEvent("Frame skipped", "in-flight limit")
                    // An on-demand view gets no other frame, so ask again. A continuous view ignores this.
                    if let requestFrame = settings.requestFrame {
                        nonisolated(unsafe) let unchecked = requestFrame
                        DispatchQueue.main.async { unchecked() }
                    }
                    return
                }
                // May block here until a drawable is free.
                let currentDrawable = try frameSignposter.withIntervalSignpost("Drawable") {
                    try surface.nextDrawable().orThrow(.resourceCreationFailure("No drawable available"))
                }
                // The view releases its drawable after each draw(); a drawable already presented cannot be waited on
                // again by a Metal 4 queue, so a repeated one is skipped.
                guard currentDrawable !== lastPresentedDrawable else {
                    skippedFrameCount += 1
                    frameSignposter.emitEvent("Frame skipped", "drawable already presented")
                    return
                }
                lastPresentedDrawable = currentDrawable
                defer {
                    timingState.commit()
                }
                let currentRenderPassDescriptor = surface.renderPassDescriptor(for: currentDrawable, configuration: configuration)
                // Size and sample count come from what this frame renders into, not from the view's settings, which
                // the main thread can change mid-frame in render-thread mode (#563).
                let drawableSize = CGSize(width: currentDrawable.texture.width, height: currentDrawable.texture.height)
                let sampleCount = currentRenderPassDescriptor.colorAttachments[0]?.texture?.sampleCount ?? 1
                // The view only reports a size when it *changes*. If the view was already sized before the delegate
                // was attached (e.g. under a .toolbar layout pass) we would keep rendering at .zero until the next
                // resize. Re-sync defensively.
                if currentDrawableSize != drawableSize {
                    currentDrawableSize = drawableSize
                    reportDrawableSize(drawableSize, to: settings.drawableSizeChange)
                    frameRenderer.invalidateSetup()
                }
                if sampleCountChanged(current: currentSampleCount, observed: sampleCount) {
                    currentSampleCount = sampleCount
                    frameRenderer.invalidateSetup()
                }
                if let depthStoreAction = settings.depthStoreAction {
                    currentRenderPassDescriptor.depthAttachment.storeAction = depthStoreAction
                }

                let currentTime: CFTimeInterval = CACurrentMediaTime()
                let frameUniforms = timingState.advance(
                    now: currentTime,
                    viewportSize: [UInt32(drawableSize.width), UInt32(drawableSize.height)]
                )
                frameTimingTracker.lastGPUTime = frameRenderer.lastGPUTime
                frameTimingTracker.lastGPUTimings = frameRenderer.lastGPUTimings
                let frameTimingStatistics = frameTimingTracker.recordFrame(timestamp: currentTime)
                let frameRequest = FrameRequest()
                let context = RenderViewContext(
                    frameUniforms: frameUniforms,
                    frameTimingStatistics: frameTimingStatistics,
                    attachedDepthTexture: currentRenderPassDescriptor.depthAttachment.texture,
                    frameRequest: frameRequest
                )
                defer {
                    if frameRequest.isRequested, let requestFrame = settings.requestFrame {
                        nonisolated(unsafe) let unchecked = requestFrame
                        // Async even on the main thread, so the next frame does not start inside this one.
                        DispatchQueue.main.async { unchecked() }
                    }
                }
                reportFrameTiming(frameTimingStatistics, to: settings.frameTimingChange)

                let t0 = CACurrentMediaTime()
                let userContent = try frameSignposter.withIntervalSignpost("Content") {
                    try settings.content(context, currentDrawableSize)
                }
                let rootElement = try buildRenderViewRootElement(
                    content: userContent,
                    captureConfiguration: settings.captureConfiguration,
                    captureSequence: settings.captureSequence,
                    device: device,
                    commandQueue: commandQueue,
                    shaderStore: settings.shaderStore ?? fallbackShaderStore,
                    renderPassDescriptor: currentRenderPassDescriptor,
                    currentDrawable: currentDrawable,
                    drawableSize: drawableSize,
                    onCompleted: { [frameRenderer] result in
                        frameRenderer.lastGPUTime = result.gpuDuration
                    },
                    onGPUTimings: { [frameRenderer] timings in
                        frameRenderer.lastGPUTimings = timings
                    }
                )
                let contentDuration = CACurrentMediaTime() - t0

                do {
                    // Commit waits for the drawable, signals it after the frame's work, then presents.
                    let residencySets = [surface.residencySet]
                    var frameResidency = settings.residency
                    frameResidency.collections.append(try updateAttachmentResidency(for: currentRenderPassDescriptor, drawableTexture: currentDrawable.texture))
                    runner.residency = frameResidency
                    try runner.submitFrame(rootElement, presenting: currentDrawable, residencySets: residencySets)
                    // Read by the next frame's statistics.
                    frameTimingTracker.lastCPUPhaseTimings = runner.system.lastPhaseTimings.map { timings in
                        var timings = timings
                        timings.content = contentDuration
                        return timings
                    }

                    if settings.diagnostics.logFrame, let timings = runner.system.lastPhaseTimings {
                        let contentMs = contentDuration * 1_000
                        let updateMs = timings.update * 1_000
                        let setupMs = timings.setup * 1_000
                        let workloadMs = timings.workload * 1_000
                        let totalMs = (contentDuration + timings.total) * 1_000
                        logger?.info("RenderView.draw: content=\(contentMs.formatted(.number.precision(.fractionLength(1))))ms update=\(updateMs.formatted(.number.precision(.fractionLength(1))))ms setup=\(setupMs.formatted(.number.precision(.fractionLength(1))))ms workload=\(workloadMs.formatted(.number.precision(.fractionLength(1))))ms total=\(totalMs.formatted(.number.precision(.fractionLength(1))))ms fps=\(frameTimingStatistics.currentFPS.formatted(.number.precision(.fractionLength(1))))")
                    }
                } catch {
                    handle(error: error)
                }
            }
        } catch {
            handle(error: error)
        }
    }

    func handle(error: Error) {
        logger?.error("Error when drawing frame #\(self.timingState.frame): \(error)")
        if settings.diagnostics.fatalErrorOnError {
            fatalError("Error when drawing #\(self.timingState.frame): \(error)")
        }
        lastErrorStorage.withLock { $0 = error }
    }
}

// MARK: - Allocation tracking

/// Tracks `RenderViewViewModel` allocations to catch regressions of per-frame churn
/// (see issues #298 / #299). It is always on. The cost is one atomic increment
/// and one dictionary lookup for each allocation.
internal final class RenderViewViewModelAllocationTracker: @unchecked Sendable {
    static let shared = RenderViewViewModelAllocationTracker()

    /// First warn after this many allocations. 1 is normal, 2 can happen across
    /// disappear/reappear, 3+ suggests per-body churn has regressed.
    private let warnThreshold = 3
    /// After the first warning, warn again every `warnInterval` additional allocations.
    private let warnInterval = 10

    private let lock = OSAllocatedUnfairLock(initialState: [String: Int]())

    func recordAllocation() {
        let count = lock.withLock { counts -> Int in
            let next = (counts["RenderViewViewModel"] ?? 0) + 1
            counts["RenderViewViewModel"] = next
            return next
        }
        if count == warnThreshold || (count > warnThreshold && (count - warnThreshold).isMultiple(of: warnInterval)) {
            logger?.warning("RenderViewViewModel has been allocated \(count) times. This may indicate per-frame allocation churn (regression of #298). See #299/#337.")
        }
    }

    /// Current allocation count. Intended for tests/diagnostics.
    var allocationCount: Int {
        lock.withLock { $0["RenderViewViewModel"] ?? 0 }
    }
}

/// Process-wide defaults for ``RenderView`` diagnostics.
///
/// These are the fallbacks used when a view has not set the equivalent environment value with
/// ``SwiftUICore/View/renderViewLogFrame(_:)`` or ``SwiftUICore/View/renderViewFatalErrorOnError(_:)``.
public enum RenderViewDebugging {
    public static var logFrame: Bool {
        SystemEnvironment.current.renderViewLogFrameEnabled
    }

    public static var fatalErrorOnCatch: Bool {
        SystemEnvironment.current.fatalErrorOnThrow
    }
}

// MARK: - RenderViewContext

/// Context information passed to the render view's content closure each frame.
///
/// Access frame timing and other per-frame information through this type.
///
/// ## Example
///
/// ```swift
/// RenderView { context, size in
///     let time = context.frameUniforms.time
///     let rotation = time * 0.5  // Rotate half a radian per second
///     // Use rotation in your rendering...
/// }
/// ```
public struct RenderViewContext {
    /// Per-frame timing and viewport information.
    public private(set) var frameUniforms: FrameUniforms

    /// Frame timing statistics computed over a rolling window.
    public private(set) var frameTimingStatistics: FrameTimingStatistics

    var attachedDepthTexture: MTLTexture?

    var frameRequest: FrameRequest?

    /// Asks for another frame after this one when the view renders on demand (`metalIsPaused(true)` or
    /// `metalEnableSetNeedsDisplay(true)`). For example, a renderer that accumulates over frames calls this until it
    /// converges. While the view renders continuously, this does nothing.
    public func requestFrame() {
        frameRequest?.isRequested = true
    }

    /// The frame's depth attachment, or `nil` if the view has no depth format.
    ///
    /// Readable only in a later pass (or after a copy), not in the pass that writes it. RenderView does not
    /// change the configuration of the attachment. To sample it, configure it yourself. For example:
    /// `.metalDepthStencilAttachmentTextureUsage([.renderTarget, .shaderRead])`,
    /// `.metalDepthStencilStorageMode(.private)` and `.metalDepthStoreAction(.store)`.
    /// Accessing a memoryless depth texture asserts.
    public var depthTexture: MTLTexture? {
        assert(attachedDepthTexture?.storageMode != .memoryless, "RenderViewContext.depthTexture is memoryless and cannot be read. Configure a non-memoryless depth storage mode.")
        return attachedDepthTexture
    }
}

/// Set by ``RenderViewContext/requestFrame()`` during a frame.
internal final class FrameRequest {
    var isRequested = false
}

// MARK: - FrameUniforms

/// Per-frame timing and viewport information.
///
/// This struct contains values that change each frame, useful for animations
/// and time-based effects.
///
/// ## Properties
///
/// - `index`: The zero-based frame number
/// - `time`: Elapsed time in seconds since rendering started
/// - `deltaTime`: Time in seconds since the previous frame
/// - `viewportSize`: The drawable size in pixels
///
/// ## Example
///
/// Pass frame uniforms to shaders:
///
/// ```swift
/// Draw { encoder in
///     encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
/// }
/// .parameter("time", value: context.frameUniforms.time)
/// ```
public struct FrameUniforms: Equatable, Sendable {
    /// The zero-based frame number, incrementing each frame.
    public var index: UInt32

    /// Elapsed time in seconds since rendering started.
    public var time: Float

    /// Time in seconds since the previous frame (useful for frame-rate independent animation).
    public var deltaTime: Float

    /// The drawable size in pixels as `[width, height]`.
    public var viewportSize: SIMD2<UInt32>

    /// Creates frame uniforms with the specified values.
    public init(index: UInt32, time: Float, deltaTime: Float, viewportSize: SIMD2<UInt32>) {
        self.index = index
        self.time = time
        self.deltaTime = deltaTime
        self.viewportSize = viewportSize
    }
}
