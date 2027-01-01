@preconcurrency import AVFoundation
import Foundation
import SayTypeCore
import Speech

enum DictationError: LocalizedError {
    case speechUnavailable
    case assetUnavailable
    case missingInputFormat
    case couldNotCreateBuffer
    case audioRouteLost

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
        case .audioRouteLost:
            "Microphone disconnected or changed. Please try dictating again."
        }
    }
}

@MainActor
final class NativeDictationService: DictationEngine {
    var requiresSpeechAuthorization: Bool { true }
    /// Goes up with every `start` and `cancel`.
    private var generation: UInt64 = 0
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
    private var deliveryMode = DictationDeliveryMode.pasteAtEnd
    private var commitHandler: ((String) -> Void)?
    private var partialHandler: ((String) -> Void)?
    /// Latest volatile phrase in `.continual`. The full transcript is not rebuilt for each update.
    private var livePartial = ""
    private var configurationErrorHandler: ((Error) -> Void)?
    private var configurationObserver: (any NSObjectProtocol)?
    private(set) var badge = ""
    private var trace: DictationSessionTrace?
    /// Exists only while a trace does.
    private var debugTap: DebugAudioTap?

    var currentText: String {
        if deliveryMode == .continual { return livePartial }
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
        deliveryMode: DictationDeliveryMode,
        trace: DictationSessionTrace?,
        onCommit: @escaping (String) -> Void,
        partial: @escaping (String) -> Void,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws {
        let generation = supersede()
        await endRecording()
        try checkCurrent(generation)
        self.deliveryMode = deliveryMode
        self.trace = trace
        commitHandler = onCommit
        partialHandler = partial
        assembler.reset()
        vocabulary = VocabularyStore.load()
        invalidateRewriteCache()

        let locale = await preferredLocale()
        try checkCurrent(generation)
        badge = locale.language.languageCode?.identifier.uppercased() ?? locale.identifier
        let transcriber = DictationTranscriber(locale: locale, preset: DictationConfiguration.preset)
        let modules: [any SpeechModule] = [transcriber]
        try await ensureAssets(for: modules)
        try checkCurrent(generation)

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
        // No suspension after this, so a superseded start never touches the newer recording.
        try checkCurrent(generation)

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
                    guard self?.generation == generation else { return }
                    self?.receive(String(result.text.characters), isFinal: result.isFinal)
                }
            } catch {
                guard self?.generation == generation else { return }
                self?.partialHandler?(self?.currentText ?? "")
            }
        }

        analysisTask = Task {
            try await analyzer.start(inputSequence: analyzerInput.stream)
        }

        let keepsAudio = trace.map { $0.deliveryMode == .pasteAtEnd || $0.keepsLiveAudio } ?? false
        debugTap = keepsAudio ? DebugAudioTap(inputFormat: naturalFormat) : nil
        installAnalyzerTap(
            on: input,
            format: naturalFormat,
            sink: AnalyzerInputSink(
                converter: converter,
                continuation: analyzerInput.continuation,
                debugTap: debugTap,
                sampleRate: naturalFormat.sampleRate,
                onAudioLevel: onAudioLevel
            )
        )
        tapInstalled = true

        // Observed before starting, so a change right after the start is not missed.
        if deliveryMode == .continual { observeConfigurationChanges(of: engine, onError: onError) }
        do {
            try engine.start()
        } catch {
            stopObservingConfigurationChanges()
            throw error
        }
        started = true
        self.engine = engine
    }

    private func receive(_ text: String, isFinal: Bool) {
        guard deliveryMode == .continual else {
            assembler.accept(text: text, isFinal: isFinal)
            partialHandler?(currentText)
            return
        }
        guard isFinal else {
            assembler.accept(text: text, isFinal: false)
            livePartial = text
            partialHandler?(text)
            return
        }
        assembler.appendFinalSegment(text)
        livePartial = ""
        let delta = assembler.drainReleasableDelta(vocabulary: vocabulary)
        if !delta.isEmpty {
            trace?.appendProcessed(delta)
            commitHandler?(delta)
        }
        partialHandler?("")
    }

    /// The system stops the engine when its input disappears. Without this, live typing would
    /// keep showing "listening" while hearing nothing. `.pasteAtEnd` keeps its existing
    /// behavior: the user can still stop and paste what was recognized.
    private func observeConfigurationChanges(of engine: AVAudioEngine, onError: @escaping (Error) -> Void) {
        configurationErrorHandler = onError
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine, !engine.isRunning else { return }
                let handler = self.configurationErrorHandler
                self.configurationErrorHandler = nil
                handler?(DictationError.audioRouteLost)
            }
        }
    }

    func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
        _ = onLoadingModel
        let generation = self.generation
        let trace = self.trace
        // Read once: after a suspension these could belong to a newer recording.
        let (analyzer, analysisTask, resultsTask) = (self.analyzer, self.analysisTask, self.resultsTask)
        teardownEngine()
        trace?.samples = debugTap?.takeAllSamples() ?? []
        continuation?.finish()

        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
            try await analysisTask?.value
        } catch {
            if generation == self.generation { await cancel() }
            throw error
        }
        // Finalization closes the result sequence. Drain it before reading the text
        // so the last final result (including whitespace/emoji revisions) is kept.
        await resultsTask?.value
        try checkCurrent(generation)

        // Read before draining, which clears the volatile text.
        trace?.rawTranscript = assembler.text
        let text: String
        switch deliveryMode {
        case .pasteAtEnd:
            text = currentText
            trace?.processedTranscript = text
        case .continual:
            text = assembler.drainRemaining(vocabulary: vocabulary)
            trace?.appendProcessed(text)
        }
        clearSession()
        return text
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
        continuation?.finish()
        let (analyzer, analysisTask, resultsTask) = (self.analyzer, self.analysisTask, self.resultsTask)
        clearSession()
        await analyzer?.cancelAndFinishNow()
        analysisTask?.cancel()
        resultsTask?.cancel()
    }

    private func stopObservingConfigurationChanges() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        configurationErrorHandler = nil
    }

    private func teardownEngine() {
        stopObservingConfigurationChanges()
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
        commitHandler = nil
        partialHandler = nil
        livePartial = ""
        deliveryMode = .pasteAtEnd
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

/// Used only from the input tap's serial callback, so the level meter needs no lock.
private final class AnalyzerInputSink: @unchecked Sendable {
    private let converter: PCMBufferConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let debugTap: DebugAudioTap?
    private let onAudioLevel: @MainActor @Sendable (Float) -> Void
    private var levelMeter: AudioLevelMeter

    init(
        converter: PCMBufferConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        debugTap: DebugAudioTap?,
        sampleRate: Double,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void
    ) {
        self.converter = converter
        self.continuation = continuation
        self.debugTap = debugTap
        self.onAudioLevel = onAudioLevel
        levelMeter = AudioLevelMeter(sampleRate: sampleRate)
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        if let level = measureLevel(of: buffer) {
            Task { @MainActor [onAudioLevel] in onAudioLevel(level) }
        }
        debugTap?.receive(buffer)
        guard let prepared = converter.convert(buffer) else {
            return
        }
        continuation.yield(AnalyzerInput(buffer: prepared))
    }

    /// Uses the loudest channel, because an interface may carry the microphone on any input.
    private func measureLevel(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let channels = buffer.floatChannelData else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        // For interleaved audio, each channel pointer is offset and `stride` skips the others.
        let stride = buffer.stride
        return levelMeter.process(frameCount: Int(buffer.frameLength)) { frame in
            var loudest: Float = 0
            for channel in 0..<channelCount {
                loudest = max(loudest, abs(channels[channel][frame * stride]))
            }
            return loudest
        }
    }
}
