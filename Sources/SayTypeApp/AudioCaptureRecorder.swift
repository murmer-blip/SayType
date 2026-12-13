@preconcurrency import AVFoundation
import Foundation

enum AudioCaptureError: LocalizedError {
    case invalidInputFormat
    case converterUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            "Could not read a valid microphone audio format."
        case .converterUnavailable:
            "Could not prepare the 16 kHz microphone audio converter."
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

    func start() throws {
        cancel()

        let engine = AVAudioEngine()
        let selectedInput = try CoreAudioInputDevice.applyPreferredInput(to: engine)
        AppLog.write("audio capture selected input \(selectedInput.name) transport=\(selectedInput.transport.rawValue)")

        let inputFormat = engine.inputNode.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }

        let converter = try Mono16kConverter(inputFormat: inputFormat, outputFormat: targetFormat)
        let accumulator = SampleAccumulator(
            initialCapacity: Self.initialSampleCapacity,
            maximumSampleCount: Self.maximumSampleCount
        )

        installCaptureTap(
            on: engine.inputNode,
            format: inputFormat,
            converter: converter,
            accumulator: accumulator
        )

        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            throw error
        }

        self.engine = engine
        self.accumulator = accumulator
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
    }

    func stop() -> [Float] {
        teardownEngine()
        let samples = accumulator?.takeAllSamples() ?? []
        accumulator = nil
        return samples
    }

    func cancel() {
        teardownEngine()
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
            self.engine = nil
        }
        activeInputFormat = nil
    }

    private func handleConfigurationChange(for changedEngine: AVAudioEngine?) {
        guard !isReconfiguring,
              let engine,
              engine === changedEngine,
              let accumulator else {
            return
        }

        let currentFormat = engine.inputNode.inputFormat(forBus: 0)
        if engine.isRunning,
           let previousFormat = activeInputFormat,
           currentFormat.isEquivalentPCMFormat(to: previousFormat) {
            return
        }

        isReconfiguring = true
        defer { isReconfiguring = false }

        AppLog.write("audio capture configuration changed; reconfiguring engine")
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        if let selected = try? CoreAudioInputDevice.applyPreferredInput(to: engine) {
            AppLog.write("audio capture reselected input \(selected.name) transport=\(selected.transport.rawValue)")
        }

        let refreshedFormat = engine.inputNode.inputFormat(forBus: 0)
        guard refreshedFormat.sampleRate > 0, refreshedFormat.channelCount > 0 else {
            AppLog.write("audio capture reconfiguration skipped: invalid input format")
            return
        }

        do {
            let converter = try Mono16kConverter(inputFormat: refreshedFormat, outputFormat: targetFormat)
            installCaptureTap(
                on: engine.inputNode,
                format: refreshedFormat,
                converter: converter,
                accumulator: accumulator
            )
            try engine.start()
            activeInputFormat = refreshedFormat
            AppLog.write("audio capture reconfigured sampleRate=\(Int(refreshedFormat.sampleRate)) channels=\(refreshedFormat.channelCount)")
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            AppLog.write("audio capture reconfiguration failed: \(error.localizedDescription)")
        }
    }
}

private func installCaptureTap(
    on input: AVAudioInputNode,
    format: AVAudioFormat,
    converter: Mono16kConverter,
    accumulator: SampleAccumulator
) {
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        converter.appendConverted(buffer, to: accumulator)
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

private final class Mono16kConverter: @unchecked Sendable {
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        if inputFormat.isEquivalentPCMFormat(to: outputFormat) {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw AudioCaptureError.converterUnavailable
            }
            self.converter = converter
        }
    }

    func appendConverted(_ input: AVAudioPCMBuffer, to accumulator: SampleAccumulator) {
        guard input.frameLength > 0 else { return }

        guard let converter else {
            guard let channelData = input.floatChannelData else { return }
            let samples = UnsafeBufferPointer(start: channelData[0], count: Int(input.frameLength))
            accumulator.append(samples)
            return
        }

        let ratio = outputFormat.sampleRate / max(inputFormat.sampleRate, 1)
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return
        }

        let inputProvider = CaptureOneShotInputProvider(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            inputProvider.next(outStatus)
        }

        switch status {
        case .haveData, .inputRanDry, .endOfStream:
            guard output.frameLength > 0, let channelData = output.floatChannelData else { return }
            let samples = UnsafeBufferPointer(start: channelData[0], count: Int(output.frameLength))
            accumulator.append(samples)
        case .error:
            return
        @unknown default:
            return
        }
    }
}

private final class CaptureOneShotInputProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(_ outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.lock()
        defer { lock.unlock() }

        guard let buffer else {
            outStatus.pointee = .noDataNow
            return nil
        }

        self.buffer = nil
        outStatus.pointee = .haveData
        return buffer
    }
}

private extension AVAudioFormat {
    func isEquivalentPCMFormat(to other: AVAudioFormat) -> Bool {
        sampleRate == other.sampleRate
            && channelCount == other.channelCount
            && commonFormat == other.commonFormat
            && isInterleaved == other.isInterleaved
    }
}
