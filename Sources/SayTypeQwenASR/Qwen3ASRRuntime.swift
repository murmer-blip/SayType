import Dispatch
import Foundation
import MLX
import SayTypeCore
import os

public struct Qwen3TranscriptionOutput: Sendable, Equatable {
    public let text: String
    public let detectedLanguage: String?
    public let processingSeconds: Double
    public let audioDurationSeconds: Double
    public let decoding: Qwen3DecodingStats

    public init(
        text: String,
        detectedLanguage: String?,
        processingSeconds: Double,
        audioDurationSeconds: Double,
        decoding: Qwen3DecodingStats = Qwen3DecodingStats()
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.processingSeconds = processingSeconds
        self.audioDurationSeconds = audioDurationSeconds
        self.decoding = decoding
    }
}

/// Holds MLX model state; all access is strictly serialized onto `Qwen3ASRRuntime.mlxQueue`.
private final class LoadedQwen3ASR: @unchecked Sendable {
    let model: Qwen3ASRModel
    let tokenizer: Qwen2BPETokenizer
    let melExtractor: Qwen3ASRMelSpectrogram
    let promptCache = Qwen3PromptCache()

    init(model: Qwen3ASRModel, tokenizer: Qwen2BPETokenizer, melExtractor: Qwen3ASRMelSpectrogram) {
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

    private enum MemoryPressureLevel: Int, Comparable {
        case normal = 0, warning = 1, critical = 2
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private final class ReleaseBox: @unchecked Sendable {
        var value: LoadedQwen3ASR?
        init(_ value: LoadedQwen3ASR) { self.value = value }
    }

    private static let logger = Logger(subsystem: "com.matthewowusu.saytype", category: "qwen3")
    private static let lowMemoryThresholdBytes: UInt64 = 10 * 1024 * 1024 * 1024 // 10 GiB
    private static let lowMemoryIdleTimeoutSeconds: TimeInterval = 45 * 60
    private static let lowMemoryDefaultCacheLimit: Int = 32 * 1024 * 1024
    private static let highMemoryDefaultCacheLimit: Int = 128 * 1024 * 1024
    private static let segmentsPerCacheClear = 4

    private let modelDirectoryProvider: @Sendable () -> URL
    private let metallibURL: URL?
    private let mlxQueue = DispatchQueue(label: "com.saytype.qwen3asr.mlx", qos: .userInitiated)
    private let pressureQueue = DispatchQueue(label: "com.saytype.qwen3asr.pressure", qos: .utility)
    private let mlxInitialized = OSAllocatedUnfairLock(initialState: false)
    private let pressureGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let idleTimeoutSeconds: TimeInterval?
    private let cacheLimitBytes: Int

    private var state: State = .unloaded
    private var loadGeneration: UInt64 = 0
    private var idleUnloadGeneration: UInt64 = 0
    private var activeRecordingSessions: Int = 0
    private var pendingTranscriptionAcquires: Int = 0
    private var evictWhenIdle: Bool = false
    private var pressureLevel: MemoryPressureLevel = .normal
    private var lastPressureGeneration: UInt64 = 0
    private var hasWarmedUp: Bool = false
    private var segmentsSinceCacheClear = 0
    private var idleUnloadTask: Task<Void, Never>?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var transcriptionWaiters: [CheckedContinuation<Void, Never>] = []

    public init(modelDirectoryProvider: @escaping @Sendable () -> URL, metallibURL: URL? = nil) {
        self.modelDirectoryProvider = modelDirectoryProvider
        self.metallibURL = metallibURL
        let isLowMemory = ProcessInfo.processInfo.physicalMemory <= Self.lowMemoryThresholdBytes
        self.idleTimeoutSeconds = isLowMemory ? Self.lowMemoryIdleTimeoutSeconds : nil
        self.cacheLimitBytes = isLowMemory ? Self.lowMemoryDefaultCacheLimit : Self.highMemoryDefaultCacheLimit
        Task { [weak self] in await self?.installMemoryPressureObserver() }
    }

    deinit {
        idleUnloadTask?.cancel()
        pressureSource?.cancel()
    }

    public var isLoaded: Bool {
        switch state {
        case .loaded, .transcribing: true
        case .unloaded, .loading: false
        }
    }

    private var hasActiveWorkOrSession: Bool {
        activeRecordingSessions > 0 || pendingTranscriptionAcquires > 0 || !transcriptionWaiters.isEmpty
    }

    private func installMemoryPressureObserver() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: pressureQueue)
        let counter = pressureGeneration
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let event = source.data
            let level: MemoryPressureLevel = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
            let gen = counter.withLock { $0 &+= 1; return $0 }
            Task { [weak self] in await self?.handleMemoryPressure(level, generation: gen) }
        }
        source.resume()
        pressureSource = source
    }

    private func handleMemoryPressure(_ level: MemoryPressureLevel, generation: UInt64) async {
        guard generation > lastPressureGeneration else { return }
        lastPressureGeneration = generation
        pressureLevel = level
        if level >= .warning {
            await unload(reason: level == .critical ? "memory_pressure_critical" : "memory_pressure_warning")
        }
    }

    /// Acquires a recording session lease preventing mid-recording eviction.
    public func beginRecordingSession() {
        activeRecordingSessions += 1
        segmentsSinceCacheClear = 0
        cancelIdleUnload()
    }

    /// Releases a recording session lease; triggers pending/pressure eviction immediately if idle.
    public func endRecordingSession() async {
        activeRecordingSessions = max(0, activeRecordingSessions - 1)
        await applyPostActivityEvictionPolicy()
    }

    /// Coalesced background load plus one-time Metal JIT warmup.
    public func prewarmInBackground() async {
        guard pressureLevel < .warning && !evictWhenIdle else { return }
        do { try await ensureLoaded() } catch { return }
        guard !Task.isCancelled, !hasWarmedUp, pressureLevel < .warning && !evictWhenIdle else { return }
        if await runWarmupIfLoaded() {
            await applyPostActivityEvictionPolicy()
        }
    }

    private func runWarmupIfLoaded() async -> Bool {
        guard case .loaded(let loaded) = state else { return false }
        cancelIdleUnload()
        state = .transcribing(loaded)
        await runOnMLXQueue {
            let warmupSamples = [Float](repeating: 0.005, count: Qwen3ASRConfig.sampleRate)
            _ = loaded.model.transcribeChunk(
                samples: warmupSamples,
                melExtractor: loaded.melExtractor,
                tokenizer: loaded.tokenizer,
                context: "",
                language: nil,
                maxTokens: 8,
                promptCache: loaded.promptCache
            )
            Memory.clearCache()
        }
        hasWarmedUp = true
        if case .transcribing = state { state = .loaded(loaded) }
        resumeAllTranscriptionWaiters()
        return true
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
                case .loaded, .transcribing: return
                case .unloaded:
                    if !hasActiveWorkOrSession || attemptedLoad { return }
                    attemptedLoad = true
                case .loading: continue
                }
            case .unloaded:
                if attemptedLoad && !hasActiveWorkOrSession { return }
                attemptedLoad = true

                loadGeneration &+= 1
                let generation = loadGeneration
                let (directory, metallib, limit, queue, flag) = (modelDirectoryProvider(), metallibURL, cacheLimitBytes, mlxQueue, mlxInitialized)

                let loadTask = Task.detached(priority: .userInitiated) { [weak self] () throws -> Void in
                    do {
                        let loadedBox = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ReleaseBox, Error>) in
                            queue.async {
                                do {
                                    Self.configureMLXIfNeeded(flag: flag, metallib: metallib, cacheLimit: limit)
                                    let (model, tokenizer) = try Qwen3ASRModel.load(from: directory)
                                    cont.resume(returning: ReleaseBox(LoadedQwen3ASR(model: model, tokenizer: tokenizer, melExtractor: Qwen3ASRMelSpectrogram())))
                                } catch { cont.resume(throwing: error) }
                            }
                        }
                        if let self {
                            await self.finishLoadingSuccess(loadedBox, generation: generation)
                        } else {
                            await Self.releaseAndClearCache(loadedBox, on: queue, initializedFlag: flag)
                        }
                    } catch {
                        await self?.finishLoadingFailure(generation: generation)
                        throw error
                    }
                }

                state = .loading(loadTask)
                try await loadTask.value

                switch state {
                case .loaded, .transcribing: return
                case .unloaded, .loading:
                    if !hasActiveWorkOrSession { return }
                }
            }
        }
    }

    private func installLoaded(_ box: ReleaseBox, generation: UInt64) -> Bool {
        guard generation == loadGeneration, case .loading = state, let loaded = box.value else { return false }
        state = .loaded(loaded)
        box.value = nil
        return true
    }

    private func finishLoadingSuccess(_ box: ReleaseBox, generation: UInt64) async {
        guard installLoaded(box, generation: generation) else {
            await Self.releaseAndClearCache(box, on: mlxQueue, initializedFlag: mlxInitialized)
            return
        }
        await applyPostActivityEvictionPolicy(unloadReason: "evict_after_load")
    }

    private func finishLoadingFailure(generation: UInt64) {
        guard generation == loadGeneration, case .loading = state else { return }
        state = .unloaded
        if !hasActiveWorkOrSession { evictWhenIdle = false }
    }

    public func transcribe(samples: [Float], context: String = "", language: String? = nil) async throws -> Qwen3TranscriptionOutput {
        let durationSeconds = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)
        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            return Qwen3TranscriptionOutput(text: "", detectedLanguage: nil, processingSeconds: 0, audioDurationSeconds: durationSeconds)
        }
        let output = try await runTranscription(samples: samples, context: context, language: language)
        await applyPostActivityEvictionPolicy()
        return output
    }

    /// Decodes one live-typing segment as a single chunk. Keep a recording session lease for the
    /// whole dictation: between segments nothing else stops the weights from being evicted.
    /// Pass `language: nil` so the user can change language at any pause.
    public func transcribeSegment(
        samples: [Float],
        context: String = "",
        language: String? = nil
    ) async throws -> Qwen3TranscriptionOutput {
        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            let durationSeconds = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)
            return Qwen3TranscriptionOutput(text: "", detectedLanguage: nil, processingSeconds: 0, audioDurationSeconds: durationSeconds)
        }
        let output = try await withExclusiveModel { [self] loaded in
            segmentsSinceCacheClear += 1
            let clearsCache = segmentsSinceCacheClear >= Self.segmentsPerCacheClear
            if clearsCache { segmentsSinceCacheClear = 0 }
            return await runOnMLXQueue {
                let output = loaded.model.transcribeSegment(
                    samples: samples,
                    melExtractor: loaded.melExtractor,
                    tokenizer: loaded.tokenizer,
                    context: context,
                    language: language,
                    promptCache: loaded.promptCache
                )
                // Frees unused buffers only. The weights and the cached prompt stay.
                if clearsCache { Memory.clearCache() }
                return output
            }
        }
        await applyPostActivityEvictionPolicy()
        return output
    }

    private func runTranscription(samples: [Float], context: String, language: String?) async throws -> Qwen3TranscriptionOutput {
        try await withExclusiveModel { [self] loaded in
            await runOnMLXQueue {
                loaded.model.transcribe(
                    samples: samples,
                    melExtractor: loaded.melExtractor,
                    tokenizer: loaded.tokenizer,
                    context: context,
                    language: language,
                    promptCache: loaded.promptCache
                )
            }
        }
    }

    /// Waits for the model and for any other decode, then marks it busy while `work` runs.
    private func withExclusiveModel(
        _ work: (LoadedQwen3ASR) async -> Qwen3TranscriptionOutput
    ) async throws -> Qwen3TranscriptionOutput {
        let loaded = try await acquireLoadedForTranscription()
        cancelIdleUnload()
        let output = await work(loaded)
        hasWarmedUp = true
        if case .transcribing = state { state = .loaded(loaded) }
        resumeAllTranscriptionWaiters()
        return output
    }

    private func acquireLoadedForTranscription() async throws -> LoadedQwen3ASR {
        pendingTranscriptionAcquires += 1
        do {
            while true {
                try Task.checkCancellation()
                switch state {
                case .loaded(let loaded):
                    state = .transcribing(loaded)
                    pendingTranscriptionAcquires = max(0, pendingTranscriptionAcquires - 1)
                    return loaded
                case .transcribing:
                    await withCheckedContinuation { transcriptionWaiters.append($0) }
                case .unloaded, .loading:
                    try await ensureLoaded()
                }
            }
        } catch {
            pendingTranscriptionAcquires = max(0, pendingTranscriptionAcquires - 1)
            await applyPostActivityEvictionPolicy()
            throw error
        }
    }

    private func resumeAllTranscriptionWaiters() {
        guard !transcriptionWaiters.isEmpty else { return }
        let waiters = transcriptionWaiters
        transcriptionWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    private func applyPostActivityEvictionPolicy(unloadReason: String? = nil) async {
        guard !hasActiveWorkOrSession else { return }
        if evictWhenIdle || pressureLevel >= .warning {
            await unload(reason: unloadReason ?? (pressureLevel >= .warning ? "post_activity_pressure" : "deferred_eviction"))
        } else {
            scheduleIdleUnloadIfNeeded()
        }
    }

    /// Evicts weights immediately if idle, otherwise marks `evictWhenIdle = true` for immediate post-session eviction.
    public func unload(reason: String) async {
        Self.logger.info("qwen3 unload reason=\(reason, privacy: .public)")
        cancelIdleUnload()
        if hasActiveWorkOrSession { evictWhenIdle = true; return }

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
            // Drop the last strong reference inside mlxQueue BEFORE Memory.clearCache() runs.
            boxToRelease = ReleaseBox(loaded)
            state = .unloaded
        }
        await Self.releaseAndClearCache(boxToRelease, on: mlxQueue, initializedFlag: mlxInitialized)
    }

    private func cancelIdleUnload() {
        idleUnloadGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadIfNeeded() {
        cancelIdleUnload()
        guard let timeout = idleTimeoutSeconds, !hasActiveWorkOrSession, case .loaded = state else { return }
        idleUnloadGeneration &+= 1
        let generation = idleUnloadGeneration
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.runIdleUnloadIfStillNeeded(generation: generation)
        }
    }

    private func runIdleUnloadIfStillNeeded(generation: UInt64) async {
        guard generation == idleUnloadGeneration else { return }
        idleUnloadTask = nil
        guard !Task.isCancelled, !hasActiveWorkOrSession, case .loaded = state else { return }
        await unload(reason: "idle_timeout")
    }

    private static func configureMLXIfNeeded(flag: OSAllocatedUnfairLock<Bool>, metallib: URL?, cacheLimit: Int) {
        let shouldConfigure = flag.withLock { initialized -> Bool in
            if initialized { return false }
            initialized = true
            return true
        }
        guard shouldConfigure else { return }
        if let metallib { GPU.metallib = metallib }
        Memory.cacheLimit = cacheLimit
    }

    private static func releaseAndClearCache(_ box: ReleaseBox?, on queue: DispatchQueue, initializedFlag: OSAllocatedUnfairLock<Bool>) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                box?.value?.promptCache.clear()
                box?.value = nil
                if initializedFlag.withLock({ $0 }) { Memory.clearCache() }
                cont.resume()
            }
        }
    }

    private func runOnMLXQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let (flag, metallib, limit) = (mlxInitialized, metallibURL, cacheLimitBytes)
        return await withCheckedContinuation { cont in
            mlxQueue.async {
                Self.configureMLXIfNeeded(flag: flag, metallib: metallib, cacheLimit: limit)
                cont.resume(returning: work())
            }
        }
    }
}
