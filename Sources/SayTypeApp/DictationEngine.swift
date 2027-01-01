import Foundation
import SayTypeCore
#if SAYTYPE_MLX
import SayTypeQwenASR
#endif

@MainActor
protocol DictationEngine: AnyObject {
    var requiresSpeechAuthorization: Bool { get }
    var currentText: String { get }
    func start(partial: @escaping (String) -> Void, onError: @escaping (Error) -> Void) async throws
    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String
    func cancel() async
}

#if SAYTYPE_MLX
@MainActor
final class BilingualDictationService: DictationEngine {
    private let runtime: Qwen3ASRRuntime
    private let recorder = AudioCaptureRecorder()
    private var vocabulary = DomainVocabulary.builtIn
    private var reloadTask: Task<Void, Error>?
    private var hasActiveSessionLease = false

    var requiresSpeechAuthorization: Bool { false }
    var currentText: String { "" }

    init(modelDirectoryProvider: @escaping @Sendable () -> URL = { Qwen3ModelManifest.modelDirectory() }) {
        self.runtime = Qwen3ASRRuntime(
            modelDirectoryProvider: modelDirectoryProvider,
            metallibURL: Bundle.main.url(forResource: "default", withExtension: "metallib")
        )
    }

    func start(partial: @escaping (String) -> Void, onError: @escaping (Error) -> Void) async throws {
        _ = partial
        await cancel()
        vocabulary = VocabularyStore.load()

        await acquireSessionLease()
        do {
            try recorder.start(onFailure: onError)
        } catch {
            await releaseSessionLease()
            throw error
        }

        let runtime = self.runtime
        reloadTask = Task {
            try await runtime.ensureLoaded()
        }
    }

    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
        let samples = recorder.stop()
        let pendingReload = reloadTask
        reloadTask = nil

        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            pendingReload?.cancel()
            await releaseSessionLease()
            AppLog.write("bilingual transcribe skipped reason=silence_or_too_short audioSec=\(String(format: "%.2f", Double(samples.count) / AudioCaptureRecorder.targetSampleRate))")
            return ""
        }

        let vocabulary = self.vocabulary
        do {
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

            if showedLoadingStatus {
                onLoadingModel(false)
            }

            let output = try await runtime.transcribe(
                samples: samples,
                context: vocabulary.bilingualContextPrompt()
            )
            await releaseSessionLease()

            AppLog.write(
                "bilingual transcribe audioSec=\(String(format: "%.2f", output.audioDurationSeconds)) procSec=\(String(format: "%.2f", output.processingSeconds)) lang=\(Qwen3DecodingStats.logSafeLanguage(output.detectedLanguage)) chars=\(output.text.count) \(output.decoding.logDescription)"
            )
            return BilingualTranscriptPostProcessor.process(output.text, vocabulary: vocabulary)
        } catch {
            await releaseSessionLease()
            throw error
        }
    }

    func cancel() async {
        recorder.cancel()
        reloadTask?.cancel()
        reloadTask = nil
        await releaseSessionLease()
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

    private func acquireSessionLease() async {
        guard !hasActiveSessionLease else { return }
        hasActiveSessionLease = true
        await runtime.beginRecordingSession()
    }

    private func releaseSessionLease() async {
        guard hasActiveSessionLease else { return }
        hasActiveSessionLease = false
        await runtime.endRecordingSession()
    }
}
#endif
