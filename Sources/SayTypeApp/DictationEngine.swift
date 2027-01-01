import Foundation
import SayTypeCore
#if SAYTYPE_MLX
import SayTypeQwenASR
#endif

/// `start` and `cancel` may be called while an earlier `start` or `stop` is still suspended. The
/// earlier call must then leave the newer recording alone, and an earlier `start` must throw.
@MainActor
protocol DictationEngine: AnyObject {
    var requiresSpeechAuthorization: Bool { get }
    /// Status text only. The whole transcript in `.pasteAtEnd`, at most the current phrase in `.continual`.
    var currentText: String { get }
    /// Language label for the recording pill. Valid once `start` has returned.
    var badge: String { get }

    /// - Parameters:
    ///   - trace: Present only during opt-in developer capture. The engine fills in microphone,
    ///     samples, decoding stats and transcripts, and releases it when the dictation ends.
    ///   - onCommit: Receives final text in order, ready to append. Never called in `.pasteAtEnd`.
    ///   - onAudioLevel: 0...1, at most 30 times a second.
    ///   - onError: Recording cannot continue. Called at most once, and never after `stop` or `cancel`.
    func start(
        deliveryMode: DictationDeliveryMode,
        trace: DictationSessionTrace?,
        onCommit: @escaping (String) -> Void,
        partial: @escaping (String) -> Void,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws

    /// Stops recording and finishes recognition. Returns the whole transcript in `.pasteAtEnd`,
    /// and only text that was not committed in `.continual`. `onCommit` may still be called until
    /// this returns, and that text comes before the returned text.
    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String
    func cancel() async
}

extension DictationEngine {
    var badge: String { "" }
}

#if SAYTYPE_MLX
@MainActor
final class BilingualDictationService: DictationEngine {
    private let runtime: Qwen3ASRRuntime
    private let recorder = AudioCaptureRecorder()
    private var vocabulary = DomainVocabulary.builtIn
    private var reloadTask: Task<Void, Error>?
    /// Goes up with every `start` and `cancel`.
    private var generation: UInt64 = 0
    /// The recording that holds the runtime's session lease.
    private var leaseGeneration: UInt64?
    private var trace: DictationSessionTrace?
    /// Exists only during a `.continual` recording.
    private var pipeline: BilingualSegmentPipeline?
    private var frameSignal: AsyncStream<Void>.Continuation?
    private var ingestTask: Task<Void, Never>?

    var requiresSpeechAuthorization: Bool { false }
    var currentText: String { "" }
    var badge: String { "EN/中文" }

    init(modelDirectoryProvider: @escaping @Sendable () -> URL = { Qwen3ModelManifest.modelDirectory() }) {
        self.runtime = Qwen3ASRRuntime(
            modelDirectoryProvider: modelDirectoryProvider,
            metallibURL: Bundle.main.url(forResource: "default", withExtension: "metallib")
        )
    }

    func start(
        deliveryMode: DictationDeliveryMode,
        trace: DictationSessionTrace?,
        onCommit: @escaping (String) -> Void,
        partial: @escaping (String) -> Void,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws {
        _ = partial
        let generation = supersede()
        await endRecording()
        try checkCurrent(generation)
        self.trace = trace
        vocabulary = VocabularyStore.load()

        await acquireSessionLease(for: generation)
        // If superseded, the newer call has already released the lease.
        try checkCurrent(generation)
        do {
            switch deliveryMode {
            case .pasteAtEnd:
                try recorder.start(onAudioLevel: onAudioLevel, onFailure: onError)
            case .continual:
                try startLive(trace: trace, onCommit: onCommit, onAudioLevel: onAudioLevel, onError: onError)
            }
            trace?.microphone = recorder.selectedInput
        } catch {
            trace?.microphone = recorder.selectedInput
            stopIngesting()
            pipeline = nil
            await releaseSessionLease(of: generation)
            throw error
        }

        let runtime = self.runtime
        reloadTask = Task {
            try await runtime.ensureLoaded()
        }
    }

    private func startLive(
        trace: DictationSessionTrace?,
        onCommit: @escaping (String) -> Void,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) throws {
        let accumulator = SampleAccumulator(uncommittedSampleCap: BilingualSegmentPipeline.uncommittedSampleCap)
        let runtime = self.runtime
        let context = vocabulary.bilingualContextPrompt()
        let pipeline = BilingualSegmentPipeline(
            accumulator: accumulator,
            vocabulary: vocabulary,
            trace: trace,
            decode: { samples in
                // No language: the user may switch between English and Mandarin at any pause.
                let output = try await runtime.transcribeSegment(samples: samples, context: context, language: nil)
                return DecodedSegment(
                    text: output.text,
                    detectedLanguage: output.detectedLanguage,
                    stats: output.decoding,
                    processingSeconds: output.processingSeconds
                )
            },
            onCommit: onCommit,
            onError: onError
        )

        // One pending wake-up is enough, because `ingest` always reads everything new.
        let (frames, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        ingestTask = Task { @MainActor [weak pipeline] in
            for await _ in frames { pipeline?.ingest() }
        }
        frameSignal = signal
        self.pipeline = pipeline

        try recorder.startLive(
            into: accumulator,
            handlers: LiveCaptureHandlers(
                onFrame: { _ in signal.yield() },
                onOverflow: { [weak pipeline] in
                    Task { @MainActor in
                        // After stop, the buffered audio is still decoded normally.
                        guard let pipeline, !pipeline.isSealed else { return }
                        pipeline.fail(AudioCaptureError.transcriptionStalled)
                    }
                }
            ),
            keepsDebugAudio: trace?.keepsLiveAudio ?? false,
            onAudioLevel: onAudioLevel,
            onFailure: onError
        )
    }

    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
        guard let pipeline else { return try await stopBatch(onLoadingModel: onLoadingModel) }
        let generation = self.generation
        self.pipeline = nil
        let debugAudio = recorder.stopLive()
        stopIngesting()
        pipeline.sealInput()

        trace?.microphone = recorder.selectedInput // The input can change while recording.
        trace?.samples = debugAudio
        trace = nil // The pipeline still holds it for the remaining decodes.
        let pendingReload = reloadTask
        reloadTask = nil

        do {
            if pipeline.hasWork {
                try await waitForModel(pendingReload, onLoadingModel: onLoadingModel)
            } else {
                pendingReload?.cancel()
            }
            let tail = try await pipeline.drain()
            await releaseSessionLease(of: generation)
            AppLog.write(
                "bilingual live segments=\(pipeline.sealedSegments) decodes=\(pipeline.decodes) procSec=\(String(format: "%.2f", pipeline.processingSeconds)) lang=\(Qwen3DecodingStats.logSafeLanguage(pipeline.detectedLanguage)) tailChars=\(tail.count) \(pipeline.stats.summaryDescription)"
            )
            return tail
        } catch {
            pipeline.cancel()
            await releaseSessionLease(of: generation)
            throw error
        }
    }

    private func stopBatch(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
        let generation = self.generation
        let samples = recorder.stop()
        let trace = self.trace
        self.trace = nil
        trace?.microphone = recorder.selectedInput // The input can change while recording.
        trace?.samples = samples
        let pendingReload = reloadTask
        reloadTask = nil

        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            pendingReload?.cancel()
            await releaseSessionLease(of: generation)
            AppLog.write("bilingual transcribe skipped reason=silence_or_too_short audioSec=\(String(format: "%.2f", Double(samples.count) / AudioCaptureRecorder.targetSampleRate))")
            return ""
        }

        let vocabulary = self.vocabulary
        do {
            try await waitForModel(pendingReload, onLoadingModel: onLoadingModel)
            let output = try await runtime.transcribe(
                samples: samples,
                context: vocabulary.bilingualContextPrompt()
            )
            await releaseSessionLease(of: generation)

            AppLog.write(
                "bilingual transcribe audioSec=\(String(format: "%.2f", output.audioDurationSeconds)) procSec=\(String(format: "%.2f", output.processingSeconds)) lang=\(Qwen3DecodingStats.logSafeLanguage(output.detectedLanguage)) chars=\(output.text.count) \(output.decoding.logDescription)"
            )
            trace?.decoding = DebugSessionRecord.Decoding(
                stats: output.decoding,
                detectedLanguage: output.detectedLanguage,
                processingSeconds: output.processingSeconds
            )
            trace?.rawTranscript = output.text
            let processed = BilingualTranscriptPostProcessor.process(output.text, vocabulary: vocabulary)
            trace?.processedTranscript = processed
            return processed
        } catch {
            await releaseSessionLease(of: generation)
            throw error
        }
    }

    /// Shows the loading status only if the model is not ready yet.
    private func waitForModel(_ pendingReload: Task<Void, Error>?, onLoadingModel: (Bool) -> Void) async throws {
        var showedLoadingStatus = false
        if let pendingReload {
            if !(await runtime.isLoaded) {
                showedLoadingStatus = true
                onLoadingModel(true)
            }
            try await pendingReload.value
        } else if !(await runtime.isLoaded) {
            showedLoadingStatus = true
            onLoadingModel(true)
            try await runtime.ensureLoaded()
        }
        if showedLoadingStatus { onLoadingModel(false) }
    }

    func cancel() async {
        supersede()
        await endRecording()
    }

    @discardableResult
    private func supersede() -> UInt64 {
        generation &+= 1
        return generation
    }

    private func checkCurrent(_ generation: UInt64) throws {
        guard generation == self.generation else { throw CancellationError() }
    }

    /// Changes this object only before its first suspension.
    private func endRecording() async {
        recorder.cancel()
        stopIngesting()
        pipeline?.cancel()
        pipeline = nil
        trace = nil
        reloadTask?.cancel()
        reloadTask = nil
        await releaseSessionLease(of: leaseGeneration)
    }

    private func stopIngesting() {
        frameSignal?.finish()
        frameSignal = nil
        ingestTask?.cancel()
        ingestTask = nil
    }

    func prewarmInBackground() async {
        AppLog.write("bilingual model prewarm started")
        await runtime.prewarmInBackground()
        let loaded = await runtime.isLoaded
        AppLog.write("bilingual model prewarm finished loaded=\(loaded)")
    }

    func unload(reason: String) async {
        AppLog.write("bilingual model unload requested reason=\(reason)")
        await runtime.unload(reason: reason)
    }

    private func acquireSessionLease(for generation: UInt64) async {
        leaseGeneration = generation
        await runtime.beginRecordingSession()
    }

    /// Does nothing if a newer recording holds the lease.
    private func releaseSessionLease(of generation: UInt64?) async {
        guard let generation, leaseGeneration == generation else { return }
        leaseGeneration = nil
        await runtime.endRecordingSession()
    }
}
#endif
