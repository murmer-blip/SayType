#if SAYTYPE_MLX
@preconcurrency import AVFoundation
import Foundation
import SayTypeCore

enum AudioCaptureError: LocalizedError {
    case invalidInputFormat
    case converterUnavailable
    case audioRouteLost
    case transcriptionStalled

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            "Could not read a valid microphone audio format."
        case .converterUnavailable:
            "Could not prepare the 16 kHz microphone audio converter."
        case .audioRouteLost:
            "Microphone disconnected or changed. Please try dictating again."
        case .transcriptionStalled:
            "Bilingual transcription could not keep up. Please try dictating again."
        }
    }
}

/// Callbacks for a live recording. All run on the tap's serial callback, never on the main actor.
struct LiveCaptureHandlers: Sendable {
    /// Called for each 30 ms frame, after its samples became readable.
    var onFrame: @Sendable (CapturedAudioFrame) -> Void
    /// Called once if undecoded audio reached the cap and samples were dropped.
    var onOverflow: @Sendable () -> Void
}

@MainActor
final class AudioCaptureRecorder {
    nonisolated static let targetSampleRate: Double = 16_000
    static let maximumSampleCount: Int = 9_600_000 // 10 minutes at 16 kHz
    private static let initialSampleCapacity: Int = 240_000 // 15 seconds at 16 kHz

    private let targetFormat: AVAudioFormat
    private var engine: AVAudioEngine?
    private var accumulator: SampleAccumulator?
    /// Whole-session copy for developer capture, only while live typing discards audio.
    private var debugAudio: SampleAccumulator?
    private var liveHandlers: LiveCaptureHandlers?
    private var onAudioLevel: (@MainActor @Sendable (Float) -> Void)?
    private var activeInputFormat: AVAudioFormat?
    private var configChangeObserver: NSObjectProtocol?
    private var onFailure: ((Error) -> Void)?
    private var isReconfiguring = false
    /// Input of the current or just-stopped recording. Cleared by `cancel()`, which every `start` runs first.
    private(set) var selectedInput: AudioInputCandidate?

    init() {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            fatalError("Could not create 16 kHz mono Float32 AVAudioFormat")
        }
        self.targetFormat = format
    }

    isolated deinit {
        teardownEngine()
    }

    /// Batch recording: everything is kept until `stop()`.
    func start(
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void = { _ in },
        onFailure: @escaping (Error) -> Void
    ) throws {
        try begin(
            accumulator: SampleAccumulator(
                initialCapacity: Self.initialSampleCapacity,
                maximumSampleCount: Self.maximumSampleCount
            ),
            live: nil,
            keepsDebugAudio: false,
            onAudioLevel: onAudioLevel,
            onFailure: onFailure
        )
    }

    /// Live recording into `accumulator`, which the caller reads and discards from.
    func startLive(
        into accumulator: SampleAccumulator,
        handlers: LiveCaptureHandlers,
        keepsDebugAudio: Bool,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onFailure: @escaping (Error) -> Void
    ) throws {
        try begin(
            accumulator: accumulator,
            live: handlers,
            keepsDebugAudio: keepsDebugAudio,
            onAudioLevel: onAudioLevel,
            onFailure: onFailure
        )
    }

    private func begin(
        accumulator: SampleAccumulator,
        live: LiveCaptureHandlers?,
        keepsDebugAudio: Bool,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
        onFailure: @escaping (Error) -> Void
    ) throws {
        cancel()
        self.onFailure = onFailure
        self.onAudioLevel = onAudioLevel
        liveHandlers = live
        debugAudio = keepsDebugAudio ? SampleAccumulator(
            initialCapacity: Self.initialSampleCapacity,
            maximumSampleCount: Self.maximumSampleCount
        ) : nil
        do {
            try configureAndStartEngine(accumulator: accumulator)
            self.accumulator = accumulator
        } catch {
            clearSession()
            throw error
        }
    }

    func stop() -> [Float] {
        teardownEngine()
        let samples = accumulator?.takeAllSamples() ?? []
        clearSession()
        return samples
    }

    /// Stops a live recording. Its samples stay readable in the caller's accumulator.
    /// Returns the developer-capture audio, which is empty unless `keepsDebugAudio` was set.
    func stopLive() -> [Float] {
        teardownEngine()
        let samples = debugAudio?.takeAllSamples() ?? []
        clearSession()
        return samples
    }

    func cancel() {
        teardownEngine()
        accumulator?.discard()
        clearSession()
        selectedInput = nil
    }

    private func clearSession() {
        onFailure = nil
        onAudioLevel = nil
        liveHandlers = nil
        accumulator = nil
        debugAudio = nil
    }

    private func teardownEngine() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            self.engine = nil
        }
        activeInputFormat = nil
    }

    @discardableResult
    private func configureAndStartEngine(accumulator: SampleAccumulator) throws -> AVAudioFormat {
        teardownEngine()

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
        self.selectedInput = selectedInput
        AppLog.write(
            "audio capture selected input \(selectedInput.name) transport=\(selectedInput.transport.rawValue) default=\(selectedInput.isDefault)"
        )

        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }

        guard let converter = PCMBufferConverter(
            inputFormat: inputFormat,
            outputFormat: targetFormat,
            copyWhenEquivalent: false
        ) else {
            throw AudioCaptureError.converterUnavailable
        }

        installCaptureTap(
            on: engine.inputNode,
            format: inputFormat,
            sink: CaptureTapSink(
                converter: converter,
                accumulator: accumulator,
                debugAudio: debugAudio,
                live: liveHandlers,
                onAudioLevel: onAudioLevel ?? { _ in }
            )
        )
        tapInstalled = true

        try engine.start()
        started = true

        self.engine = engine
        self.activeInputFormat = inputFormat
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self, weak engine] _ in
            Task { @MainActor [weak self, weak engine] in
                self?.handleConfigurationChange(for: engine)
            }
        }
        return inputFormat
    }

    private func handleConfigurationChange(for changedEngine: AVAudioEngine?) {
        guard !isReconfiguring,
              let engine,
              engine === changedEngine,
              let accumulator else {
            return
        }

        let currentFormat = engine.inputNode.outputFormat(forBus: 0)
        if engine.isRunning,
           let previousFormat = activeInputFormat,
           currentFormat.isEquivalentPCMFormat(to: previousFormat) {
            return
        }

        isReconfiguring = true
        defer { isReconfiguring = false }

        AppLog.write("audio capture configuration changed; reconfiguring engine")
        do {
            let refreshedFormat = try configureAndStartEngine(accumulator: accumulator)
            AppLog.write("audio capture reconfigured sampleRate=\(Int(refreshedFormat.sampleRate)) channels=\(refreshedFormat.channelCount)")
        } catch {
            AppLog.write("audio capture reconfiguration failed: \(error.localizedDescription)")
            let handler = onFailure
            cancel()
            handler?(AudioCaptureError.audioRouteLost)
        }
    }
}

private func installCaptureTap(on input: AVAudioInputNode, format: AVAudioFormat, sink: CaptureTapSink) {
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        sink.receive(buffer)
    }
}

/// Used only from one tap's serial callback. A reconfigured engine gets a new sink, which
/// continues at the buffer's current position.
private final class CaptureTapSink: @unchecked Sendable {
    private let converter: PCMBufferConverter
    private let accumulator: SampleAccumulator
    private let debugAudio: SampleAccumulator?
    private let live: LiveCaptureHandlers?
    private let onAudioLevel: @MainActor @Sendable (Float) -> Void
    private var levelMeter = AudioLevelMeter(sampleRate: AudioCaptureRecorder.targetSampleRate)
    private var frameMeter: CaptureFrameMeter
    private var reportedOverflow = false

    init(
        converter: PCMBufferConverter,
        accumulator: SampleAccumulator,
        debugAudio: SampleAccumulator?,
        live: LiveCaptureHandlers?,
        onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void
    ) {
        self.converter = converter
        self.accumulator = accumulator
        self.debugAudio = debugAudio
        self.live = live
        self.onAudioLevel = onAudioLevel
        frameMeter = CaptureFrameMeter(startSample: accumulator.totalSamplesWritten)
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let converted = converter.convert(buffer),
              let channelData = converted.floatChannelData else {
            return
        }
        let samples = UnsafeBufferPointer(start: channelData[0], count: Int(converted.frameLength))
        if let level = levelMeter.process(samples) {
            Task { @MainActor [onAudioLevel] in onAudioLevel(level) }
        }
        debugAudio?.append(samples)

        guard let live else {
            accumulator.append(samples)
            return
        }
        let stored = accumulator.appendReportingRange(samples)
        frameMeter.process(UnsafeBufferPointer(rebasing: samples.prefix(stored.count)), onFrame: live.onFrame)
        if stored.count < samples.count, !reportedOverflow {
            reportedOverflow = true
            live.onOverflow()
        }
    }
}
#endif
