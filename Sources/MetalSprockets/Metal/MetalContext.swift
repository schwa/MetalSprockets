import Foundation
import Metal
import MetalSprocketsSupport
import os

// Like Runner, this context stays on one isolation domain and is deliberately not Sendable.
internal final class MetalContext {
    private struct InFlightSubmission {
        let commands: CommandResources
        let allocations: [any MTLAllocation]
        let completion: SubmissionCompletion
    }

    let device: any MTLDevice
    let commandQueue: any MTL4CommandQueue
    let completionEvent: any MTLSharedEvent

    private var reusableCommands: [CommandResources] = []
    private let scratchCapacity: Int
    private(set) var maximumInFlightSubmissions: Int
    private var isEncoding = false
    // Completion callbacks are delivered on a user-interactive queue so a UI-interactive caller blocking in
    // waitForResult does not wait on a lower-QoS signaling thread (priority inversion).
    private let completionListener = MTLSharedEventListener(dispatchQueue: DispatchQueue(label: "MetalSprockets.completion", qos: .userInteractive))
    private var inFlight: [UInt64: InFlightSubmission] = [:]
    private let residency: ResidencyTracker
    // Allocations of retired submissions whose residency release is deferred until the next commit, so a steady scene
    // re-acquires the same allocations before releasing them and makes no residency-set change. Flushed on commit, on
    // any immediate-flush retire, and on drain.
    private var pendingResidencyRelease: [any MTLAllocation] = []
    let pipelines: ContextPipelines
    var residencyConfiguration = ResidencyConfiguration()
    private var depthStencilStates: [DepthState: any MTLDepthStencilState] = [:]
    private var lastDepthStencilState: (state: DepthState, value: any MTLDepthStencilState)?
    /// Installed on every command buffer when shader logging is on. Logging is per submission, not per subtree.
    let logState: (any MTLLogState)?

    /// The context-owned residency set, attached to the queue. It contains only allocations used by live recordings.
    var residencySet: any MTLResidencySet { residency.residencySet }
    var residentAllocationCount: Int { residency.trackedCount }
    var residencyCommitCount: Int { residency.commitCount }
    private var lastSubmissionIdentifier: UInt64 = 0
    /// The identifier the recording in progress will commit with. Submission is not reentrant, so this is stable
    /// for the whole recording.
    var nextSubmissionIdentifier: UInt64 { lastSubmissionIdentifier + 1 }
    private var submissionCommitted: (@Sendable (UInt64, String?) -> Void)?
    // Faulted from off-isolation completion callbacks, so it needs its own lock.
    private let faultState = OSAllocatedUnfairLock(initialState: false)
    private let terminalHandler: OSAllocatedUnfairLock<(@Sendable (SubmissionResult) -> Void)?>
    private let resultDelivery: ResultDelivery

    /// A finite default deadline for a single submission. Lifecycle owners can override it for each context.
    /// It is a conservative safety limit, not a frame budget.
    let submissionTimeout: Duration

    var isFaulted: Bool { faultState.withLock { $0 } }

    var canSubmit: Bool { inFlight.count < maximumInFlightSubmissions && !isFaulted }

    /// Sets the CPU-side notification invoked synchronously on the committing isolation when a recording is submitted
    /// to the queue. It always precedes that recording's terminal result. It is not a GPU-start notification.
    func onSubmissionCommitted(_ handler: @escaping @Sendable (UInt64, String?) -> Void) {
        submissionCommitted = handler
    }

    /// Sets the terminal-result handler. Results arrive serially, exactly once each, in submission order. A submission
    /// that never resolves holds back later results until it completes or an awaiting caller times it out.
    func onSubmissionTerminated(_ handler: @escaping @Sendable (SubmissionResult) -> Void) {
        terminalHandler.withLock { $0 = handler }
    }

    init(device: any MTLDevice, commandQueue: (any MTL4CommandQueue)? = nil, maximumInFlightSubmissions: Int = 3, submissionTimeout: Duration = .seconds(5), scratchCapacity: Int = 4_096, shaderLogging: ShaderLogging.Configuration? = .systemDefault, pipelineStore: PipelineStore? = nil) throws {
        self.submissionTimeout = submissionTimeout
        if let shaderLogging {
            let descriptor = MTLLogStateDescriptor()
            descriptor.bufferSize = shaderLogging.bufferSize
            let logState = try device.makeLogState(descriptor: descriptor)
            let handler = shaderLogging.handler
            logState.addLogHandler { _, _, _, message in handler(message) }
            self.logState = logState
        } else {
            self.logState = nil
        }
        let terminalHandler = OSAllocatedUnfairLock<(@Sendable (SubmissionResult) -> Void)?>(initialState: nil)
        self.terminalHandler = terminalHandler
        self.resultDelivery = ResultDelivery { result in
            terminalHandler.withLock { $0 }?(result)
        }
        guard maximumInFlightSubmissions > 0 else {
            throw MetalSprocketsError.configurationError("maximumInFlightSubmissions must be positive.")
        }
        self.maximumInFlightSubmissions = maximumInFlightSubmissions
        self.scratchCapacity = scratchCapacity
        try Self.validateDevice(
            supportsMetal4: device.supportsMetalSprockets,
            deviceIdentifier: ObjectIdentifier(device),
            queueDeviceIdentifier: commandQueue.map { ObjectIdentifier($0.device) },
            deviceName: device.name
        )
        self.device = device
        self.commandQueue = try commandQueue ?? device.makeMTL4CommandQueue(descriptor: MTL4CommandQueueDescriptor())
        self.completionEvent = try device.makeSharedEvent().orThrow(.resourceCreationFailure("Could not create the Metal 4 completion event"))
        self.completionEvent.signaledValue = 0
        self.residency = try ResidencyTracker(device: device)
        if let pipelineStore, pipelineStore.device !== device {
            throw MetalSprocketsError.configurationError("The pipeline store belongs to device '\(pipelineStore.device.name)', not '\(device.name)'.")
        }
        self.pipelines = ContextPipelines(store: try pipelineStore ?? PipelineStore(device: device))
        self.commandQueue.addResidencySet(residency.residencySet)
    }

    @discardableResult
    func submit(presenting presentable: (any Presentable)? = nil, _ encode: (RecordingScope) throws -> Void) throws -> Submission {
        guard !isEncoding else {
            throw MetalSprocketsError.configurationError("Cannot submit recursively while encoding on the same runner.")
        }
        try waitForSubmissionCapacity()
        guard lastSubmissionIdentifier < UInt64.max else {
            throw MetalSprocketsError.validationError("Metal 4 submission identifiers are exhausted.")
        }
        isEncoding = true
        defer {
            isEncoding = false
            pipelines.endFrame()
        }
        let commands: CommandResources
        if let reused = reusableCommands.popLast() {
            reused.reset()
            commands = reused
        } else {
            commands = try CommandResources(device: device, scratchCapacity: scratchCapacity)
        }
        if let logState {
            let options = MTL4CommandBufferOptions()
            options.logState = logState
            commands.commandBuffer.beginCommandBuffer(allocator: commands.allocator, options: options)
        } else {
            commands.commandBuffer.beginCommandBuffer(allocator: commands.allocator)
        }
        let scope = RecordingScope(context: self, commands: commands)
        let resources: RecordingScope.Resources
        do {
            try scope.configureResidency(residencyConfiguration)
            // Attach the scratch residency set while the command buffer is open. An owner (the visionOS compositor)
            // can end the command buffer during `encode`, so attaching afterwards trips the residency-set validation
            // assertion. The set is persistent and commits as buffers register, so attaching it empty is fine.
            try scope.attachResidencySet(commands.scratch.resources.residencySet)
            try encode(scope)
            if !commands.scratch.usedBuffers.isEmpty {
                scope.retainResourceCollection(commands.scratch.resources)
                for buffer in commands.scratch.usedBuffers {
                    try scope.retainAllocation(buffer)
                }
            }
            resources = try scope.finish()
        } catch {
            scope.endCommandBuffer()
            scope.invalidate()
            reusableCommands.append(commands)
            throw error
        }
        scope.endCommandBuffer()
        return commit(commands, resources: resources, presenting: presentable)
    }

    func setMaximumInFlightSubmissions(_ limit: Int) throws {
        guard limit > 0 else {
            throw MetalSprocketsError.configurationError("maximumInFlightSubmissions must be positive.")
        }
        maximumInFlightSubmissions = limit
        if reusableCommands.count > limit {
            reusableCommands.removeLast(reusableCommands.count - limit)
        }
    }

    func waitForSubmissionCapacity() throws {
        try retireCompletedSubmissions(flushResidency: false)
        while !canSubmit, let identifier = inFlight.keys.min(), let submission = inFlight[identifier], !isFaulted {
            try waitForResult(Submission(identifier: identifier, completion: submission.completion))
            try retireCompletedSubmissions(flushResidency: false)
        }
        try checkFault()
    }

    nonisolated(nonsending) func awaitSubmissionCapacity() async throws {
        try Task.checkCancellation()
        try retireCompletedSubmissions(flushResidency: false)
        while !canSubmit, !isFaulted {
            guard let identifier = inFlight.keys.min(), let submission = inFlight[identifier] else {
                break
            }
            try await awaitResult(Submission(identifier: identifier, completion: submission.completion))
            try retireCompletedSubmissions(flushResidency: false)
        }
        try Task.checkCancellation()
        try checkFault()
    }

    func checkFault() throws {
        guard !isFaulted else {
            throw MetalSprocketsError.validationError("The Metal 4 context is faulted after a GPU failure or timeout. Create a new context to resume rendering.")
        }
    }

    /// Awaits a submission with the context deadline, faulting the context if the deadline elapses first.
    /// Runs on the caller's isolation so the non-`Sendable` context never leaves its owning domain.
    @discardableResult
    nonisolated(nonsending) func awaitResult(_ submission: Submission, timeout: Duration? = nil) async throws -> SubmissionResult {
        let deadline = timeout ?? submissionTimeout
        let faultState = faultState
        return try await withThrowingTaskGroup(of: SubmissionResult.self) { group in
            group.addTask { try await submission.waitForResult() }
            group.addTask {
                try await Task.sleep(for: deadline)
                submission.completion.markTimedOut()
                return try await submission.waitForResult()
            }
            let result = try await group.next().orThrow(.generic("Metal 4 submission produced no result"))
            group.cancelAll()
            if result.outcome != .completed {
                faultState.withLock { $0 = true }
            }
            return result
        }
    }

    /// Blocks until a submission ends or the deadline passes, faulting the context on timeout or failure.
    /// Use this only from synchronous roots. Async callers use `awaitResult`. Terminal results arrive on a different
    /// thread from the caller, so a block here cannot deadlock delivery.
    @discardableResult
    func waitForResult(_ submission: Submission, timeout: Duration? = nil) throws -> SubmissionResult {
        let deadline = timeout ?? submissionTimeout
        let semaphore = DispatchSemaphore(value: 0)
        submission.onTerminated { _ in semaphore.signal() }
        let seconds = Double(deadline.components.seconds) + Double(deadline.components.attoseconds) / 1e18
        if semaphore.wait(timeout: .now() + seconds) == .timedOut {
            submission.completion.markTimedOut()
        }
        let result = try submission.resolvedResult.orThrow(.generic("Metal 4 submission produced no result"))
        if result.outcome != .completed {
            faultState.withLock { $0 = true }
        }
        return result
    }

    /// Commits a recording. With a presentable target, the order is: wait for the target, commit, signal the target,
    /// present, then signal completion, so display never reads a partially rendered target.
    private func commit(_ commands: CommandResources, resources: RecordingScope.Resources, presenting presentable: (any Presentable)?) -> Submission {
        let commandBuffer = commands.commandBuffer
        var resources = resources
        resources.allocations = residency.acquire(resources.allocations)
        flushPendingResidencyRelease()
        resources.owners.append(commandQueue)
        resources.owners.append(completionEvent)
        resources.owners.append(completionListener)
        lastSubmissionIdentifier += 1
        let identifier = lastSubmissionIdentifier
        let completion = SubmissionCompletion(submissionIdentifier: identifier, label: commandBuffer.label, commandBuffer: commandBuffer, allocator: commands.allocator, resources: resources)
        inFlight[identifier] = InFlightSubmission(commands: commands, allocations: resources.allocations, completion: completion)
        completion.retainUntilCompleted()
        let faultState = faultState
        let resultDelivery = resultDelivery
        completion.onTerminated { result in
            if result.outcome != .completed {
                faultState.withLock { $0 = true }
            }
            resultDelivery.deliver(result)
        }
        for handler in resources.terminalHandlers {
            completion.onTerminated(handler)
        }
        let commitInterval = frameSignposter.beginInterval("Commit", id: frameSignposter.makeSignpostID(), "submission \(identifier)")
        defer { frameSignposter.endInterval("Commit", commitInterval) }
        // Native MTL4CommandQueue.commit cannot fail, so notifying first is observably equivalent and guarantees the
        // commit notification precedes any terminal result.
        presentable?.waitForAvailability(on: commandQueue)
        submissionCommitted?(identifier, commandBuffer.label)
        for handler in resources.committedHandlers {
            handler(identifier)
        }
        completionEvent.notify(completionListener, atValue: identifier) { _, _ in
            completion.recordEvent()
        }
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { feedback in
            let error = feedback.error.map { error in
                let nativeError = error as NSError
                return Submission.Failure.gpuFailure(domain: nativeError.domain, code: nativeError.code, message: nativeError.localizedDescription)
            }
            completion.recordFeedback(error: error, gpuStartTime: feedback.gpuStartTime, gpuEndTime: feedback.gpuEndTime)
        }
        commandQueue.commit([commandBuffer], options: options)
        if let presentable {
            presentable.signalCompletion(on: commandQueue)
            presentable.present()
        }
        commandQueue.signalEvent(completionEvent, value: identifier)
        return Submission(identifier: identifier, completion: completion)
    }

    /// Awaits every submitted recording, then retires the successful ones. Failed or timed-out work stays quarantined
    /// with its resources.
    nonisolated(nonsending) func drain(timeout: Duration? = nil) async throws {
        let outstanding = inFlight.sorted { $0.key < $1.key }
        for (identifier, submission) in outstanding {
            _ = try await awaitResult(Submission(identifier: identifier, completion: submission.completion), timeout: timeout)
        }
        try retireCompletedSubmissions()
    }

    /// Blocking form of ``drain(timeout:)`` for synchronous roots, such as a render thread shutting down.
    func drainBlocking(timeout: Duration? = nil) throws {
        let outstanding = inFlight.sorted { $0.key < $1.key }
        for (identifier, submission) in outstanding {
            _ = try waitForResult(Submission(identifier: identifier, completion: submission.completion), timeout: timeout)
        }
        try retireCompletedSubmissions()
    }

    var inFlightCount: Int { inFlight.count }

    /// Returns a cached depth-stencil state, so steady-state draws never allocate one.
    func depthStencilState(_ state: DepthState) throws -> any MTLDepthStencilState {
        // Consecutive draws almost always share a state, so skip hashing in that case.
        if let last = lastDepthStencilState, last.state == state {
            return last.value
        }
        if let cached = depthStencilStates[state] {
            lastDepthStencilState = (state, cached)
            return cached
        }
        let descriptor = MTLDepthStencilDescriptor()
        descriptor.depthCompareFunction = state.compare
        descriptor.isDepthWriteEnabled = state.isWriteEnabled
        descriptor.frontFaceStencil = state.frontStencil?.makeDescriptor()
        descriptor.backFaceStencil = state.backStencil?.makeDescriptor()
        let created = try device.makeDepthStencilState(descriptor: descriptor).orThrow(.resourceCreationFailure("Could not create a depth-stencil state"))
        depthStencilStates[state] = created
        lastDepthStencilState = (state, created)
        return created
    }

    /// Signals `event` after all work committed to this context's queue so far. Dependencies across queues must be explicit.
    /// A queue barrier cannot order work on another queue.
    func signalEvent(_ event: any MTLEvent, value: UInt64) {
        commandQueue.signalEvent(event, value: value)
    }

    /// Makes work committed after this call wait for `event` to reach `value`.
    func waitForEvent(_ event: any MTLEvent, value: UInt64) {
        commandQueue.waitForEvent(event, value: value)
    }

    /// Retires completed submissions. By default, it releases their residency immediately. With `flushResidency: false`,
    /// the release goes into `pendingResidencyRelease`. The next `commit` flushes it after it acquires the allocations of
    /// the new frame. Thus a steady scene does not remove and add the same allocations again every frame.
    func retireCompletedSubmissions(flushResidency: Bool = true) throws {
        for (identifier, submission) in inFlight where submission.completion.isRetiredSuccessfully {
            pendingResidencyRelease.append(contentsOf: submission.allocations)
            if reusableCommands.count < maximumInFlightSubmissions {
                reusableCommands.append(submission.commands)
            }
            inFlight.removeValue(forKey: identifier)
        }
        if flushResidency {
            flushPendingResidencyRelease()
        }
    }

    private func flushPendingResidencyRelease() {
        guard !pendingResidencyRelease.isEmpty else {
            return
        }
        residency.release(pendingResidencyRelease)
        pendingResidencyRelease.removeAll(keepingCapacity: true)
    }

    static func validateDevice(supportsMetal4: Bool, deviceIdentifier: ObjectIdentifier, queueDeviceIdentifier: ObjectIdentifier?, deviceName: String) throws {
        guard supportsMetal4 else {
            throw MetalSprocketsError.deviceCababilityFailure("Device '\(deviceName)' does not support Metal 4. Select a Metal 4-capable device; there is no legacy fallback.")
        }
        if let queueDeviceIdentifier, queueDeviceIdentifier != deviceIdentifier {
            throw MetalSprocketsError.configurationError("The injected Metal 4 queue belongs to another device. Use the same device for the queue and renderer context.")
        }
    }
}
