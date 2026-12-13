#if SAYTYPE_MLX
@preconcurrency import AVFoundation
import Foundation

enum AudioCaptureError: LocalizedError {
    case invalidInputFormat
    case converterUnavailable
    case audioRouteLost

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            "Could not read a valid microphone audio format."
        case .converterUnavailable:
            "Could not prepare the 16 kHz microphone audio converter."
        case .audioRouteLost:
            "Microphone disconnected or changed. Please try dictating again."
        }
    }
}

@MainActor
final class AudioCaptureRecorder {
    static let targetSampleRate: Double = 16_000
    static let maximumSampleCount: Int = 9_600_000 // 10 minutes at 16 kHz
    private static let initialSampleCapacity: Int = 240_000 // 15 seconds at 16 kHz

    private let targetFormat: AVAudioFormat
    private var engine: AVAudioEngine?
    private var accumulator: SampleAccumulator?
    private var activeInputFormat: AVAudioFormat?
    private var configChangeObserver: NSObjectProtocol?
    private var onFailure: ((Error) -> Void)?
    private var isReconfiguring = false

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

    func start(onFailure: @escaping (Error) -> Void) throws {
        cancel()
        self.onFailure = onFailure

        let accumulator = SampleAccumulator(
            initialCapacity: Self.initialSampleCapacity,
            maximumSampleCount: Self.maximumSampleCount
        )
        do {
            try configureAndStartEngine(accumulator: accumulator)
            self.accumulator = accumulator
        } catch {
            self.onFailure = nil
            throw error
        }
    }

    func stop() -> [Float] {
        teardownEngine()
        onFailure = nil
        let samples = accumulator?.takeAllSamples() ?? []
        accumulator = nil
        return samples
    }

    func cancel() {
        teardownEngine()
        onFailure = nil
        accumulator?.discard()
        accumulator = nil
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
            converter: converter,
            accumulator: accumulator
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

private func installCaptureTap(
    on input: AVAudioInputNode,
    format: AVAudioFormat,
    converter: PCMBufferConverter,
    accumulator: SampleAccumulator
) {
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        guard let converted = converter.convert(buffer),
              let channelData = converted.floatChannelData else {
            return
        }
        let samples = UnsafeBufferPointer(start: channelData[0], count: Int(converted.frameLength))
        accumulator.append(samples)
    }
}

private final class SampleAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumSampleCount: Int
    private var samples: [Float]
    private var loggedCapReached = false

    init(initialCapacity: Int, maximumSampleCount: Int) {
        self.maximumSampleCount = maximumSampleCount
        self.samples = []
        self.samples.reserveCapacity(min(initialCapacity, maximumSampleCount))
    }

    func append(_ buffer: UnsafeBufferPointer<Float>) {
        guard !buffer.isEmpty else { return }

        var shouldLogCap = false
        lock.lock()
        let remaining = maximumSampleCount - samples.count
        if remaining > 0 {
            if buffer.count <= remaining {
                samples.append(contentsOf: buffer)
            } else {
                samples.append(contentsOf: buffer.prefix(remaining))
                if !loggedCapReached {
                    loggedCapReached = true
                    shouldLogCap = true
                }
            }
        } else if !loggedCapReached {
            loggedCapReached = true
            shouldLogCap = true
        }
        lock.unlock()

        if shouldLogCap {
            AppLog.write("audio capture reached maximum safety cap samples=\(maximumSampleCount)")
        }
    }

    func takeAllSamples() -> [Float] {
        lock.lock()
        let result = samples
        samples = []
        lock.unlock()
        return result
    }

    func discard() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}
#endif
