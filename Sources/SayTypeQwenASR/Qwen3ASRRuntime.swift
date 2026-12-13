import Dispatch
import Foundation
import MLX

public struct Qwen3TranscriptionOutput: Sendable, Equatable {
    public let text: String
    public let detectedLanguage: String?
    public let processingSeconds: Double
    public let audioDurationSeconds: Double

    public init(
        text: String,
        detectedLanguage: String?,
        processingSeconds: Double,
        audioDurationSeconds: Double
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.processingSeconds = processingSeconds
        self.audioDurationSeconds = audioDurationSeconds
    }
}

public struct Qwen3MemorySnapshot: Sendable, Equatable {
    public let activeBytes: Int
    public let cacheBytes: Int
    public let peakBytes: Int

    public init(activeBytes: Int, cacheBytes: Int, peakBytes: Int) {
        self.activeBytes = activeBytes
        self.cacheBytes = cacheBytes
        self.peakBytes = peakBytes
    }
}

public enum Qwen3MemoryPressureLevel: Int, Comparable, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: Qwen3MemoryPressureLevel, rhs: Qwen3MemoryPressureLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Strictly confined to `Qwen3ASRRuntime.mlxQueue`.
private final class MLXQueueState: @unchecked Sendable {
    var initialized: Bool = false

    func configureIfNeeded(metallib: URL?, cacheLimit: Int) {
        guard !initialized else { return }
        if let metallib {
            GPU.metallib = metallib
        }
        Memory.cacheLimit = cacheLimit
        initialized = true
    }
}

/// Strictly confined to `Qwen3ASRRuntime.pressureQueue`.
private final class PressureQueueState: @unchecked Sendable {
    var generation: UInt64 = 0

    func nextGeneration() -> UInt64 {
        generation &+= 1
        return generation
    }
}

/// Holds MLX model state; all access is strictly serialized onto `Qwen3ASRRuntime.mlxQueue`.
private final class LoadedQwen3ASR: @unchecked Sendable {
    let model: Qwen3ASRModel
    let tokenizer: Qwen2BPETokenizer
    let melExtractor: Qwen3ASRMelSpectrogram

    init(
        model: Qwen3ASRModel,
        tokenizer: Qwen2BPETokenizer,
        melExtractor: Qwen3ASRMelSpectrogram
    ) {
        self.model = model
        self.tokenizer = tokenizer
        self.melExtractor = melExtractor
    }
}

/// Manages Qwen3-ASR lifecycle, GPU memory limits, pressure-driven eviction, idle timeout,
/// recording-session leases, and coalesced parallel loading on a dedicated serial MLX queue.
public actor Qwen3ASRRuntime {
    private enum State {
        case unloaded
        case loading(Task<Void, Error>)
        case loaded(LoadedQwen3ASR)
        case transcribing(LoadedQwen3ASR)
    }

    private static let lowMemoryThresholdBytes: UInt64 = 10 * 1024 * 1024 * 1024 // 10 GiB
    private static let lowMemoryIdleTimeoutSeconds: TimeInterval = 45 * 60 // 45 minutes
    private static let lowMemoryDefaultCacheLimit: Int = 32 * 1024 * 1024 // 32 MB
    private static let highMemoryDefaultCacheLimit: Int = 128 * 1024 * 1024 // 128 MB

    private let modelDirectoryProvider: @Sendable () -> URL
    private let metallibURL: URL?
    private let mlxQueue = DispatchQueue(label: "com.saytype.qwen3asr.mlx", qos: .userInitiated)
    private let pressureQueue = DispatchQueue(label: "com.saytype.qwen3asr.pressure", qos: .utility)
    private let mlxQueueState = MLXQueueState()
    private let pressureQueueState = PressureQueueState()
    private let idleTimeoutSeconds: TimeInterval?

    private var state: State = .unloaded
    private var loadGeneration: UInt64 = 0
    private var idleUnloadGeneration: UInt64 = 0
    private var deferredEvictionGeneration: UInt64 = 0
    private var activeRecordingSessions: Int = 0
    private var pendingTranscriptionAcquires: Int = 0
    private var evictWhenIdle: Bool = false
    private var pressureLevel: Qwen3MemoryPressureLevel = .normal
    private var lastPressureGeneration: UInt64 = 0
    private var hasWarmedUp: Bool = false
    private var cacheLimitBytes: Int
    private var idleUnloadTask: Task<Void, Never>?
    private var deferredEvictionTask: Task<Void, Never>?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var transcriptionWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        modelDirectoryProvider: @escaping @Sendable () -> URL,
        metallibURL: URL? = nil
    ) {
        self.modelDirectoryProvider = modelDirectoryProvider
        self.metallibURL = metallibURL

        let physicalMemory = ProcessInfo.processInfo.physicalMemory
        let isLowMemoryMac = physicalMemory <= Self.lowMemoryThresholdBytes
        self.idleTimeoutSeconds = isLowMemoryMac ? Self.lowMemoryIdleTimeoutSeconds : nil
        self.cacheLimitBytes = isLowMemoryMac
            ? Self.lowMemoryDefaultCacheLimit
            : Self.highMemoryDefaultCacheLimit

        // Start level-triggered memory pressure monitoring after init completes.
        Task { [weak self] in
            await self?.installMemoryPressureObserver()
        }
    }

    deinit {
        idleUnloadTask?.cancel()
        deferredEvictionTask?.cancel()
        pressureSource?.cancel()
    }

    private var hasActiveWorkOrSession: Bool {
        activeRecordingSessions > 0
            || pendingTranscriptionAcquires > 0
            || !transcriptionWaiters.isEmpty
    }

    private func installMemoryPressureObserver() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: pressureQueue
        )
        let counter = pressureQueueState
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let event = source.data
            let level: Qwen3MemoryPressureLevel
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else {
                level = .normal
            }
            let generation = counter.nextGeneration()
            Task { [weak self] in
                await self?.handleMemoryPressure(level, generation: generation)
            }
        }
        source.resume()
        self.pressureSource = source
    }

    public func handleMemoryPressure(_ level: Qwen3MemoryPressureLevel, generation: UInt64) async {
        guard generation > lastPressureGeneration else { return }
        lastPressureGeneration = generation
        pressureLevel = level
        if level >= .warning {
            let reason = level == .critical ? "memory_pressure_critical" : "memory_pressure_warning"
            await unload(reason: reason)
        }
    }

    public var currentMemoryPressureLevel: Qwen3MemoryPressureLevel {
        pressureLevel
    }

    public var isLoaded: Bool {
        switch state {
        case .loaded, .transcribing:
            return true
        case .unloaded, .loading:
            return false
        }
    }

    /// Reports whether MLX has been initialized on `mlxQueue` without triggering Metal initialization.
    public func isMLXInitialized() async -> Bool {
        let queueState = mlxQueueState
        return await withCheckedContinuation { continuation in
            mlxQueue.async {
                continuation.resume(returning: queueState.initialized)
            }
        }
    }

    public func setCacheLimit(_ bytes: Int) async {
        cacheLimitBytes = max(0, bytes)
        let limit = cacheLimitBytes
        await runOnMLXQueue {
            Memory.cacheLimit = limit
        }
    }

    public func memorySnapshot() async -> Qwen3MemorySnapshot {
        await runOnMLXQueue {
            let s = Memory.snapshot()
            return Qwen3MemorySnapshot(
                activeBytes: s.activeMemory,
                cacheBytes: s.cacheMemory,
                peakBytes: s.peakMemory
            )
        }
    }

    public func resetPeakMemory() async {
        await runOnMLXQueue {
            GPU.resetPeakMemory()
        }
    }

    /// Computes log-mel spectrogram on the runtime's MLX queue (ensuring metallib is configured first).
    public func extractMelFeatures(samples: [Float]) async -> (bins: Int, frames: Int, values: [Float]) {
        await runOnMLXQueue {
            let extractor = Qwen3ASRMelSpectrogram()
            return extractor.extractFeaturesValues(from: samples)
        }
    }

    /// Acquires a recording session lease preventing mid-recording eviction.
    public func beginRecordingSession() {
        activeRecordingSessions += 1
        cancelIdleUnload()
        cancelDeferredEviction()
    }

    /// Releases a recording session lease; triggers pending/pressure eviction immediately if idle.
    public func endRecordingSession() {
        activeRecordingSessions = max(0, activeRecordingSessions - 1)
        guard !hasActiveWorkOrSession else { return }

        if evictWhenIdle || pressureLevel >= .warning {
            scheduleDeferredEvictionIfNeeded()
            return
        }
        scheduleIdleUnloadIfNeeded()
    }

    /// Coalesced background load plus one-time Metal JIT warmup.
    public func prewarmInBackground() async {
        guard pressureLevel < .warning && !evictWhenIdle else { return }
        do {
            try await ensureLoaded()
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        guard !hasWarmedUp else { return }
        guard pressureLevel < .warning && !evictWhenIdle else { return }

        var didWarmup = false
        do {
            if case .loaded(let loaded) = state {
                cancelIdleUnload()
                cancelDeferredEviction()
                state = .transcribing(loaded)
                await runOnMLXQueue {
                    let warmupSamples = [Float](repeating: 0.005, count: Qwen3ASRConfig.sampleRate)
                    _ = loaded.model.transcribeChunk(
                        samples: warmupSamples,
                        melExtractor: loaded.melExtractor,
                        tokenizer: loaded.tokenizer,
                        context: "",
                        language: nil,
                        maxTokens: 8
                    )
                    Memory.clearCache()
                }
                hasWarmedUp = true
                if case .transcribing = state {
                    state = .loaded(loaded)
                }
                resumeAllTranscriptionWaiters()
                didWarmup = true
            }
        }

        if didWarmup {
            await applyPostActivityEvictionPolicy()
        }
    }

    /// Coalesced unstructured model load (cancelling a caller never poisons the shared load task).
    public func ensureLoaded() async throws {
        var attemptedLoad = false
        while true {
            try Task.checkCancellation()
            switch state {
            case .loaded, .transcribing:
                return
            case .loading(let task):
                try await task.value
                switch state {
                case .loaded, .transcribing:
                    return
                case .unloaded:
                    if !hasActiveWorkOrSession || attemptedLoad {
                        return
                    }
                    attemptedLoad = true
                case .loading:
                    continue
                }
            case .unloaded:
                if attemptedLoad && !hasActiveWorkOrSession {
                    return
                }
                attemptedLoad = true

                loadGeneration &+= 1
                let generation = loadGeneration
                let directory = modelDirectoryProvider()
                let metallib = metallibURL
                let limit = cacheLimitBytes
                let queue = mlxQueue
                let queueState = mlxQueueState

                let loadTask = Task.detached(priority: .userInitiated) { [weak self] () throws -> Void in
                    do {
                        let loadedBox = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ReleaseBox, Error>) in
                            queue.async {
                                do {
                                    queueState.configureIfNeeded(metallib: metallib, cacheLimit: limit)
                                    let (model, tokenizer) = try Qwen3ASRModel.load(from: directory)
                                    let mel = Qwen3ASRMelSpectrogram()
                                    continuation.resume(
                                        returning: ReleaseBox(
                                            LoadedQwen3ASR(
                                                model: model,
                                                tokenizer: tokenizer,
                                                melExtractor: mel
                                            )
                                        )
                                    )
                                } catch {
                                    continuation.resume(throwing: error)
                                }
                            }
                        }
                        if let self {
                            await self.finishLoadingSuccess(loadedBox, generation: generation)
                        } else {
                            await Self.releaseAndClearCache(loadedBox, on: queue, queueState: queueState)
                        }
                    } catch {
                        await self?.finishLoadingFailure(generation: generation)
                        throw error
                    }
                }

                state = .loading(loadTask)
                try await loadTask.value

                switch state {
                case .loaded, .transcribing:
                    return
                case .unloaded, .loading:
                    if !hasActiveWorkOrSession {
                        return
                    }
                }
            }
        }
    }

    private func finishLoadingSuccess(_ box: ReleaseBox, generation: UInt64) async {
        var installed = false
        do {
            if generation == loadGeneration, case .loading = state, let loaded = box.value {
                state = .loaded(loaded)
                box.value = nil
                installed = true
            }
        }

        guard installed else {
            await releaseAndClearCacheOnMLXQueue(box)
            return
        }

        if !hasActiveWorkOrSession && (evictWhenIdle || pressureLevel >= .warning) {
            await unload(reason: "evict_after_load")
        } else if !hasActiveWorkOrSession {
            scheduleIdleUnloadIfNeeded()
        }
    }

    private func finishLoadingFailure(generation: UInt64) {
        guard generation == loadGeneration, case .loading = state else {
            return
        }
        state = .unloaded
        if !hasActiveWorkOrSession {
            evictWhenIdle = false
        }
    }

    public func transcribe(
        samples: [Float],
        context: String = "",
        language: String? = nil
    ) async throws -> Qwen3TranscriptionOutput {
        let durationSeconds = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)
        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            return Qwen3TranscriptionOutput(
                text: "",
                detectedLanguage: nil,
                processingSeconds: 0,
                audioDurationSeconds: durationSeconds
            )
        }

        let output: Qwen3TranscriptionOutput
        do {
            let loaded = try await acquireLoadedForTranscription()
            cancelIdleUnload()
            cancelDeferredEviction()

            output = await runOnMLXQueue { () -> Qwen3TranscriptionOutput in
                loaded.model.transcribe(
                    samples: samples,
                    melExtractor: loaded.melExtractor,
                    tokenizer: loaded.tokenizer,
                    context: context,
                    language: language
                )
            }

            hasWarmedUp = true
            if case .transcribing = state {
                state = .loaded(loaded)
            }
            resumeAllTranscriptionWaiters()
        }

        await applyPostActivityEvictionPolicy()
        return output
    }

    private func acquireLoadedForTranscription() async throws -> LoadedQwen3ASR {
        pendingTranscriptionAcquires += 1
        var acquired = false
        defer {
            pendingTranscriptionAcquires = max(0, pendingTranscriptionAcquires - 1)
            if !acquired && !hasActiveWorkOrSession {
                if evictWhenIdle || pressureLevel >= .warning {
                    scheduleDeferredEvictionIfNeeded()
                } else {
                    scheduleIdleUnloadIfNeeded()
                }
            }
        }

        while true {
            try Task.checkCancellation()
            switch state {
            case .loaded(let loaded):
                state = .transcribing(loaded)
                acquired = true
                return loaded
            case .transcribing:
                await withCheckedContinuation { continuation in
                    transcriptionWaiters.append(continuation)
                }
            case .unloaded, .loading:
                try await ensureLoaded()
            }
        }
    }

    private func resumeAllTranscriptionWaiters() {
        guard !transcriptionWaiters.isEmpty else { return }
        let waiters = transcriptionWaiters
        transcriptionWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func applyPostActivityEvictionPolicy() async {
        guard !hasActiveWorkOrSession else { return }
        if evictWhenIdle || pressureLevel >= .warning {
            await unload(reason: pressureLevel >= .warning ? "post_transcribe_pressure" : "deferred_eviction")
        } else {
            scheduleIdleUnloadIfNeeded()
        }
    }

    /// Evicts weights immediately if idle, otherwise marks `evictWhenIdle = true` for immediate post-session eviction.
    public func unload(reason: String) async {
        _ = reason
        cancelIdleUnload()
        cancelDeferredEviction()

        if hasActiveWorkOrSession {
            evictWhenIdle = true
            return
        }

        let boxToRelease: ReleaseBox?
        switch state {
        case .unloaded:
            evictWhenIdle = false
            boxToRelease = nil
        case .loading, .transcribing:
            evictWhenIdle = true
            return
        case .loaded(let loaded):
            evictWhenIdle = false
            // Extract into a short scope via ReleaseBox so the last strong reference drops
            // inside mlxQueue BEFORE Memory.clearCache() runs.
            boxToRelease = ReleaseBox(loaded)
            state = .unloaded
        }

        await releaseAndClearCacheOnMLXQueue(boxToRelease)
    }

    private func cancelDeferredEviction() {
        deferredEvictionGeneration &+= 1
        deferredEvictionTask?.cancel()
        deferredEvictionTask = nil
    }

    private func scheduleDeferredEvictionIfNeeded() {
        guard !hasActiveWorkOrSession && (evictWhenIdle || pressureLevel >= .warning) else { return }
        switch state {
        case .loaded:
            break
        case .unloaded:
            evictWhenIdle = false
            return
        case .loading, .transcribing:
            return
        }
        guard deferredEvictionTask == nil else { return }

        deferredEvictionGeneration &+= 1
        let generation = deferredEvictionGeneration
        deferredEvictionTask = Task { [weak self] in
            await self?.runDeferredEvictionIfStillNeeded(generation: generation)
        }
    }

    private func runDeferredEvictionIfStillNeeded(generation: UInt64) async {
        guard generation == deferredEvictionGeneration else { return }
        deferredEvictionTask = nil
        guard !Task.isCancelled else { return }
        guard !hasActiveWorkOrSession && (evictWhenIdle || pressureLevel >= .warning) else { return }
        await unload(reason: pressureLevel >= .warning ? "deferred_pressure_eviction" : "deferred_eviction")
    }

    private func cancelIdleUnload() {
        idleUnloadGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadIfNeeded() {
        cancelIdleUnload()
        guard let timeout = idleTimeoutSeconds, !hasActiveWorkOrSession else { return }
        guard case .loaded = state else { return }

        idleUnloadGeneration &+= 1
        let generation = idleUnloadGeneration
        idleUnloadTask = Task { [weak self] in
            let nanos = UInt64(timeout * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.runIdleUnloadIfStillNeeded(generation: generation)
        }
    }

    private func runIdleUnloadIfStillNeeded(generation: UInt64) async {
        guard generation == idleUnloadGeneration else { return }
        idleUnloadTask = nil
        guard !Task.isCancelled else { return }
        guard !hasActiveWorkOrSession else { return }
        guard case .loaded = state else { return }
        await unload(reason: "idle_timeout")
    }

    private final class ReleaseBox: @unchecked Sendable {
        var value: LoadedQwen3ASR?
        init(_ value: LoadedQwen3ASR) { self.value = value }
    }

    private func releaseAndClearCacheOnMLXQueue(_ box: ReleaseBox?) async {
        await Self.releaseAndClearCache(box, on: mlxQueue, queueState: mlxQueueState)
    }

    private static func releaseAndClearCache(
        _ box: ReleaseBox?,
        on queue: DispatchQueue,
        queueState: MLXQueueState
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                box?.value = nil
                if queueState.initialized {
                    Memory.clearCache()
                }
                continuation.resume()
            }
        }
    }

    private func runOnMLXQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let queueState = mlxQueueState
        let metallib = metallibURL
        let limit = cacheLimitBytes
        return await withCheckedContinuation { continuation in
            mlxQueue.async {
                queueState.configureIfNeeded(metallib: metallib, cacheLimit: limit)
                continuation.resume(returning: work())
            }
        }
    }
}
