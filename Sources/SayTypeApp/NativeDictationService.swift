@preconcurrency import AVFoundation
import Foundation
import SayTypeCore
import Speech

enum DictationError: LocalizedError {
    case speechUnavailable
    case assetUnavailable
    case missingInputFormat
    case couldNotCreateBuffer

    var errorDescription: String? {
        switch self {
        case .speechUnavailable:
            "Apple on-device dictation is unavailable for this locale."
        case .assetUnavailable:
            "Apple dictation assets are not available on this Mac."
        case .missingInputFormat:
            "Could not find a microphone format for Apple dictation."
        case .couldNotCreateBuffer:
            "Could not prepare microphone audio for Apple dictation."
        }
    }
}

@MainActor
final class NativeDictationService: DictationEngine {
    var requiresSpeechAuthorization: Bool { true }
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: DictationTranscriber?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analysisTask: Task<Void, Error>?
    private var resultsTask: Task<Void, Never>?
    private var assembler = TranscriptAssembler()
    private var vocabulary = DomainVocabulary.builtIn
    private var cachedRawText: String?
    private var cachedRewrittenText = ""
    private var partialHandler: ((String) -> Void)?
    private var trace: DictationSessionTrace?
    /// Exists only while a trace does.
    private var debugTap: DebugAudioTap?

    var currentText: String {
        let rawText = assembler.text
        // Swift equality ignores normalization differences that affect regex matches.
        if let cachedRawText, cachedRawText.utf8.elementsEqual(rawText.utf8) {
            return cachedRewrittenText
        }
        let rewritten = vocabulary.rewrite(rawText)
        cachedRawText = rawText
        cachedRewrittenText = rewritten
        return rewritten
    }

    func start(
        trace: DictationSessionTrace?,
        partial: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws {
        _ = onError
        await cancel()
        self.trace = trace
        partialHandler = partial
        assembler.reset()
        vocabulary = VocabularyStore.load()
        invalidateRewriteCache()

        let locale = await preferredLocale()
        let transcriber = DictationTranscriber(locale: locale, preset: DictationConfiguration.preset)
        let modules: [any SpeechModule] = [transcriber]
        try await ensureAssets(for: modules)

        let engine = AVAudioEngine()
        var started = false
        var tapInstalled = false
        defer {
            if !started {
                if tapInstalled {
                    engine.inputNode.removeTap(onBus: 0)
                }
                engine.stop()
                engine.reset()
            }
        }

        let selectedInput = try CoreAudioInputDevice.applyPreferredInput(to: engine)
        trace?.microphone = selectedInput
        AppLog.write(
            "selected input \(selectedInput.name) transport=\(selectedInput.transport.rawValue) default=\(selectedInput.isDefault)"
        )

        let input = engine.inputNode
        let naturalFormat = input.inputFormat(forBus: 0)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules,
            considering: naturalFormat
        ) else {
            throw DictationError.missingInputFormat
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        )
        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        await applyVocabularyContext(to: analyzer)

        let analyzerInput = AnalyzerInputStream.make(bufferingNewest: 32)
        continuation = analyzerInput.continuation
        guard let converter = PCMBufferConverter(inputFormat: naturalFormat, outputFormat: analyzerFormat) else {
            throw DictationError.couldNotCreateBuffer
        }

        self.analyzer = analyzer
        self.transcriber = transcriber

        resultsTask = Task { @MainActor [weak self, transcriber] in
            do {
                for try await result in transcriber.results {
                    self?.assembler.accept(text: String(result.text.characters), isFinal: result.isFinal)
                    self?.partialHandler?(self?.currentText ?? "")
                }
            } catch {
                self?.partialHandler?(self?.currentText ?? "")
            }
        }

        analysisTask = Task {
            try await analyzer.start(inputSequence: analyzerInput.stream)
        }

        debugTap = trace == nil ? nil : DebugAudioTap(inputFormat: naturalFormat)
        installAnalyzerTap(
            on: input,
            format: naturalFormat,
            sink: AnalyzerInputSink(
                converter: converter,
                continuation: analyzerInput.continuation,
                debugTap: debugTap
            )
        )
        tapInstalled = true

        try engine.start()
        started = true
        self.engine = engine
    }

    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
        _ = onLoadingModel
        teardownEngine()
        trace?.samples = debugTap?.takeAllSamples() ?? []
        continuation?.finish()

        try await analyzer?.finalizeAndFinishThroughEndOfInput()
        try await analysisTask?.value
        // Finalization closes the result sequence. Drain it before reading the text
        // so the last final result (including whitespace/emoji revisions) is kept.
        await resultsTask?.value

        let text = currentText
        trace?.rawTranscript = assembler.text
        trace?.processedTranscript = text
        clearSession()
        return text
    }

    func cancel() async {
        teardownEngine()
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        analysisTask?.cancel()
        resultsTask?.cancel()
        clearSession()
    }

    private func teardownEngine() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
        self.engine = nil
    }

    private func clearSession() {
        teardownEngine()
        analyzer = nil
        transcriber = nil
        continuation = nil
        analysisTask = nil
        resultsTask = nil
        partialHandler = nil
        trace = nil
        debugTap = nil
        invalidateRewriteCache()
    }

    private func invalidateRewriteCache() {
        cachedRawText = nil
        cachedRewrittenText = ""
    }

    private func applyVocabularyContext(to analyzer: SpeechAnalyzer) async {
        let hints = vocabulary.recognitionHints
        guard !hints.isEmpty else { return }

        let context = AnalysisContext()
        context.contextualStrings[.general] = hints
        do {
            try await analyzer.setContext(context)
            AppLog.write("applied domain vocabulary hints=\(hints.count)")
        } catch {
            AppLog.write("domain vocabulary context failed: \(error.localizedDescription)")
        }
    }

    private func preferredLocale() async -> Locale {
        let inputSource = KeyboardInputSourceSnapshot.current()
        let (locale, preference) = await SpeechLocaleResolver.preferredLocale(for: inputSource)
        AppLog.write(
            "speech locale \(locale.identifier) preference=\(preference.displayName) inputSource=\(inputSource.logDescription)"
        )
        return locale
    }

    private func ensureAssets(for modules: [any SpeechModule]) async throws {
        switch await AssetInventory.status(forModules: modules) {
        case .installed:
            return
        case .supported, .downloading:
            AppLog.write("speech assets installing before recording")
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else {
                return
            }
            try await request.downloadAndInstall()
            AppLog.write("speech assets installed before recording")
        case .unsupported:
            throw DictationError.assetUnavailable
        @unknown default:
            throw DictationError.assetUnavailable
        }
    }
}

private struct AnalyzerInputStream {
    let stream: AsyncStream<AnalyzerInput>
    let continuation: AsyncStream<AnalyzerInput>.Continuation

    static func make(bufferingNewest count: Int) -> AnalyzerInputStream {
        var capturedContinuation: AsyncStream<AnalyzerInput>.Continuation?
        let stream = AsyncStream<AnalyzerInput>(bufferingPolicy: .bufferingNewest(count)) { continuation in
            capturedContinuation = continuation
        }
        guard let capturedContinuation else {
            fatalError("AsyncStream did not provide a continuation")
        }
        return AnalyzerInputStream(stream: stream, continuation: capturedContinuation)
    }
}

private func installAnalyzerTap(
    on input: AVAudioInputNode,
    format: AVAudioFormat,
    sink: AnalyzerInputSink
) {
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        sink.receive(buffer)
    }
}

private final class AnalyzerInputSink: @unchecked Sendable {
    private let converter: PCMBufferConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let debugTap: DebugAudioTap?

    init(
        converter: PCMBufferConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        debugTap: DebugAudioTap?
    ) {
        self.converter = converter
        self.continuation = continuation
        self.debugTap = debugTap
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        debugTap?.receive(buffer)
        guard let prepared = converter.convert(buffer) else {
            return
        }
        continuation.yield(AnalyzerInput(buffer: prepared))
    }
}
