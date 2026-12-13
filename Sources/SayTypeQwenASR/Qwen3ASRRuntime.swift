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

private enum MemoryPressureLevel: Int, Comparable, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2

    static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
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
        case loading(Task<LoadedQwen3ASR, Error>)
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
    private let idleTimeoutSeconds: TimeInterval?

    private var state: State = .unloaded
    private var activeRecordingSessions: Int = 0
    private var evictWhenIdle: Bool = false
    private var pressureLevel: MemoryPressureLevel = .normal
    private var hasWarmedUp: Bool = false
    private var configuredMLXEnvironment: Bool = false
    private var cacheLimitBytes: Int
    private var idleUnloadTask: Task<Void, Never>?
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
        pressureSource?.cancel()
    }

    private func installMemoryPressureObserver() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: pressureQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let event = source.data
            let level: MemoryPressureLevel
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else {
                level = .normal
            }
            Task { [weak self] in
                await self?.handleMemoryPressure(level)
            }
        }
        source.resume()
        self.pressureSource = source
    }

    private func handleMemoryPressure(_ level: MemoryPressureLevel) async {
        pressureLevel = level
        if level >= .warning {
            let reason = level == .critical ? "memory_pressure_critical" : "memory_pressure_warning"
            await unload(reason: reason)
        }
    }

    public var isLoaded: Bool {
        switch state {
        case .loaded, .transcribing:
            return true
        case .unloaded, .loading:
            return false
        }
    }

    public func setCacheLimit(_ bytes: Int) async {
        cacheLimitBytes = max(0, bytes)
        let configured = configuredMLXEnvironment
        let metallib = metallibURL
        let limit = cacheLimitBytes
        await runOnMLXQueue {
            if !configured, let metallib {
                GPU.metallib = metallib
            }
            Memory.cacheLimit = limit
        }
        configuredMLXEnvironment = true
    }

    public func memorySnapshot() async -> Qwen3MemorySnapshot {
        let configured = configuredMLXEnvironment
        let metallib = metallibURL
        let limit = cacheLimitBytes
        let snapshot = await runOnMLXQueue { () -> Qwen3MemorySnapshot in
            if !configured {
                if let metallib {
                    GPU.metallib = metallib
                }
                Memory.cacheLimit = limit
            }
            let s = Memory.snapshot()
            return Qwen3MemorySnapshot(
                activeBytes: s.activeMemory,
                cacheBytes: s.cacheMemory,
                peakBytes: s.peakMemory
            )
        }
        configuredMLXEnvironment = true
        return snapshot
    }

    public func resetPeakMemory() async {
        await runOnMLXQueue {
            GPU.resetPeakMemory()
        }
    }

    /// Computes log-mel spectrogram on the runtime's MLX queue (ensuring metallib is configured first).
    public func extractMelFeatures(samples: [Float]) async -> (bins: Int, frames: Int, values: [Float]) {
        let configured = configuredMLXEnvironment
        let metallib = metallibURL
        let limit = cacheLimitBytes
        let result = await runOnMLXQueue { () -> (bins: Int, frames: Int, values: [Float]) in
            if !configured {
                if let metallib {
                    GPU.metallib = metallib
                }
                Memory.cacheLimit = limit
            }
            let extractor = Qwen3ASRMelSpectrogram()
            return extractor.extractFeaturesValues(from: samples)
        }
        configuredMLXEnvironment = true
        return result
    }

    /// Acquires a recording session lease preventing mid-recording eviction.
    public func beginRecordingSession() {
        activeRecordingSessions += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    /// Releases a recording session lease; triggers pending/pressure eviction immediately if idle.
    public func endRecordingSession() {
        activeRecordingSessions = max(0, activeRecordingSessions - 1)
        guard activeRecordingSessions == 0 else { return }

        if evictWhenIdle || pressureLevel >= .warning {
            if case .loaded = state {
                Task { await self.unload(reason: "deferred_eviction") }
            }
            return
        }
        scheduleIdleUnloadIfNeeded()
    }

    /// Coalesced background load plus one-time Metal JIT warmup.
    public func prewarmInBackground() async {
        do {
            try await ensureLoaded()
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        guard !hasWarmedUp else { return }

        if case .loaded(let loaded) = state {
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
            resumeNextTranscriptionWaiter()
            await applyPostActivityEvictionPolicy()
        }
    }

    /// Coalesced unstructured model load (cancelling a caller never poisons the shared load task).
    public func ensureLoaded() async throws {
        while true {
            try Task.checkCancellation()
            switch state {
            case .loaded, .transcribing:
                return
            case .loading(let task):
                _ = try await task.value
                // Re-check actor state after suspension (e.g., if evicted immediately on completion).
                continue
            case .unloaded:
                let directory = modelDirectoryProvider()
                let metallib = metallibURL
                let limit = cacheLimitBytes
                let queue = mlxQueue

                let loadTask = Task.detached(priority: .userInitiated) { () throws -> LoadedQwen3ASR in
                    try await withCheckedThrowingContinuation { continuation in
                        queue.async {
                            do {
                                if let metallib {
                                    GPU.metallib = metallib
                                }
                                Memory.cacheLimit = limit
                                let (model, tokenizer) = try Qwen3ASRModel.load(from: directory)
                                let mel = Qwen3ASRMelSpectrogram()
                                continuation.resume(
                                    returning: LoadedQwen3ASR(
                                        model: model,
                                        tokenizer: tokenizer,
                                        melExtractor: mel
                                    )
                                )
                            } catch {
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                }

                state = .loading(loadTask)
                configuredMLXEnvironment = true

                // Commit the unstructured load result to actor state independently of caller cancellation.
                let commitTask = Task { [weak self] in
                    do {
                        let loaded = try await loadTask.value
                        await self?.finishLoadingSuccess(loaded, matching: loadTask)
                    } catch {
                        await self?.finishLoadingFailure(matching: loadTask)
                    }
                }

                _ = try await loadTask.value
                await commitTask.value
                if case .loaded = state {
                    return
                }
                if case .transcribing = state {
                    return
                }
                // If an eviction happened concurrently right after load, loop to satisfy caller.
            }
        }
    }

    private func finishLoadingSuccess(_ loaded: LoadedQwen3ASR, matching task: Task<LoadedQwen3ASR, Error>) async {
        guard case .loading(let currentTask) = state, currentTask == task else {
            return
        }
        state = .loaded(loaded)
        if activeRecordingSessions == 0 && (evictWhenIdle || pressureLevel >= .warning) {
            await unload(reason: "evict_after_load")
        } else if activeRecordingSessions == 0 {
            scheduleIdleUnloadIfNeeded()
        }
    }

    private func finishLoadingFailure(matching task: Task<LoadedQwen3ASR, Error>) {
        guard case .loading(let currentTask) = state, currentTask == task else {
            return
        }
        state = .unloaded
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

        let loaded = try await acquireLoadedForTranscription()
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        let output = await runOnMLXQueue { () -> Qwen3TranscriptionOutput in
            let res = loaded.model.transcribe(
                samples: samples,
                melExtractor: loaded.melExtractor,
                tokenizer: loaded.tokenizer,
                context: context,
                language: language
            )
            return res
        }

        hasWarmedUp = true
        if case .transcribing = state {
            state = .loaded(loaded)
        }
        resumeNextTranscriptionWaiter()
        await applyPostActivityEvictionPolicy()
        return output
    }

    private func acquireLoadedForTranscription() async throws -> LoadedQwen3ASR {
        while true {
            switch state {
            case .loaded(let loaded):
                state = .transcribing(loaded)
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

    private func resumeNextTranscriptionWaiter() {
        guard !transcriptionWaiters.isEmpty else { return }
        let next = transcriptionWaiters.removeFirst()
        next.resume()
    }

    private func applyPostActivityEvictionPolicy() async {
        guard activeRecordingSessions == 0 else { return }
        if evictWhenIdle || pressureLevel >= .warning {
            await unload(reason: pressureLevel >= .warning ? "post_transcribe_pressure" : "deferred_eviction")
        } else {
            scheduleIdleUnloadIfNeeded()
        }
    }

    /// Evicts weights immediately if idle, otherwise marks `evictWhenIdle = true` for immediate post-session eviction.
    public func unload(reason: String) async {
        _ = reason
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        if activeRecordingSessions > 0 {
            evictWhenIdle = true
            return
        }

        switch state {
        case .unloaded:
            evictWhenIdle = false
            await runOnMLXQueue {
                Memory.clearCache()
            }
        case .loading, .transcribing:
            evictWhenIdle = true
        case .loaded:
            evictWhenIdle = false
            // Extract into a short scope via ReleaseBox so the last strong reference drops
            // inside mlxQueue BEFORE Memory.clearCache() runs.
            let box: ReleaseBox?
            if case .loaded(let loaded) = state {
                box = ReleaseBox(loaded)
            } else {
                box = nil
            }
            state = .unloaded
            await releaseAndClearCacheOnMLXQueue(box)
        }
    }

    private func scheduleIdleUnloadIfNeeded() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard let timeout = idleTimeoutSeconds, activeRecordingSessions == 0 else { return }
        guard case .loaded = state else { return }

        idleUnloadTask = Task { [weak self] in
            let nanos = UInt64(timeout * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.unload(reason: "idle_timeout")
        }
    }

    private final class ReleaseBox: @unchecked Sendable {
        var value: LoadedQwen3ASR?
        init(_ value: LoadedQwen3ASR) { self.value = value }
    }

    private func releaseAndClearCacheOnMLXQueue(_ box: ReleaseBox?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            mlxQueue.async {
                box?.value = nil
                Memory.clearCache()
                continuation.resume()
            }
        }
    }

    private func runOnMLXQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            mlxQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func runOnMLXQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            mlxQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
