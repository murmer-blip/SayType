@preconcurrency import AVFoundation
import Foundation

/// Mirrors Apple-mode microphone buffers as 16 kHz mono Float32. Exists only while debug capture is on.
final class DebugAudioTap: @unchecked Sendable {
    private static let maximumSampleCount = 9_600_000 // 10 minutes at 16 kHz

    private let converter: PCMBufferConverter
    private let accumulator = SampleAccumulator(
        initialCapacity: 240_000,
        maximumSampleCount: DebugAudioTap.maximumSampleCount
    )

    init?(inputFormat: AVAudioFormat) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ), let converter = PCMBufferConverter(
            inputFormat: inputFormat, outputFormat: format, copyWhenEquivalent: false
        ) else { return nil }
        self.converter = converter
    }

    /// Called serially by the input tap; `PCMBufferConverter` is never used from another thread.
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let converted = converter.convert(buffer), let channels = converted.floatChannelData else { return }
        accumulator.append(UnsafeBufferPointer(start: channels[0], count: Int(converted.frameLength)))
    }

    func takeAllSamples() -> [Float] {
        accumulator.takeAllSamples()
    }
}
