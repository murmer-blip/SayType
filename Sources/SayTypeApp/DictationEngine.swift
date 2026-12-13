import Foundation
import SayTypeCore
#if SAYTYPE_MLX
import SayTypeQwenASR
#endif

@MainActor
protocol DictationEngine: AnyObject {
    var requiresSpeechAuthorization: Bool { get }
    var currentText: String { get }
    func start(partial: @escaping (String) -> Void) async throws
    func stop(onStatus: @escaping (String) -> Void) async throws -> String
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

    init(modelDirectoryProvider: @escaping @Sendable () -> URL = { Qwen3ModelManifest.defaultModelDirectory() }) {
        let metallibURL = Self.resolveBundledMetallibURL()
        self.runtime = Qwen3ASRRuntime(
            modelDirectoryProvider: modelDirectoryProvider,
            metallibURL: metallibURL
        )
    }

    func start(partial: @escaping (String) -> Void) async throws {
        _ = partial
        await cancel()
        vocabulary = VocabularyStore.load()

        await acquireSessionLease()
        do {
            try recorder.start()
        } catch {
            await releaseSessionLease()
            throw error
        }

        let runtime = self.runtime
        reloadTask = Task {
            try await runtime.ensureLoaded()
        }
    }

    func stop(onStatus: @escaping (String) -> Void) async throws -> String {
        let samples = recorder.stop()
        let pendingReload = reloadTask
        reloadTask = nil
        let vocabulary = self.vocabulary

        do {
            var showedLoadingStatus = false
            if let pendingReload {
                if !(await runtime.isLoaded) {
                    showedLoadingStatus = true
                    onStatus("Loading model…")
                }
                try await pendingReload.value
            } else if !(await runtime.isLoaded) {
                showedLoadingStatus = true
                onStatus("Loading model…")
                try await runtime.ensureLoaded()
            }

            if showedLoadingStatus {
                onStatus("")
            }

            let context = vocabulary.bilingualContextPrompt()
            let output = try await runtime.transcribe(samples: samples, context: context)
            await releaseSessionLease()

            AppLog.write(
                "bilingual transcribe audioSec=\(String(format: "%.2f", output.audioDurationSeconds)) procSec=\(String(format: "%.2f", output.processingSeconds)) lang=\(output.detectedLanguage ?? "unknown") chars=\(output.text.count)"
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

    private static func resolveBundledMetallibURL() -> URL? {
        guard let resourceURL = Bundle.main.resourceURL else { return nil }
        let candidate = resourceURL
            .appendingPathComponent("mlx-swift_Cmlx.bundle", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("default.metallib", isDirectory: false)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}
#endif
