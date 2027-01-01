import Foundation

/// Encodes mono Float32 samples as a canonical 44-byte-header PCM16 RIFF/WAVE file.
public enum PCM16WAV {
    public static let headerByteCount = 44

    /// Scale 32768 matches how CoreAudio reads PCM16 back to Float32, so replay has unity gain.
    @inline(__always)
    static func quantize(_ sample: Float) -> Int16 {
        guard !sample.isNaN else { return 0 }
        return Int16(max(-32_768, min(32_767, (sample * 32_768).rounded())))
    }

    public static func encode(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        let payload = samples.count * MemoryLayout<Int16>.size
        precondition(payload <= Int(UInt32.max) - 36, "WAV payload exceeds RIFF limit")
        var data = Data(capacity: headerByteCount + payload)

        func append(_ tag: String) { data.append(contentsOf: tag.utf8) }
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append("RIFF"); append(UInt32(36 + payload)); append("WAVE")
        append("fmt "); append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)) // byte rate
        append(UInt16(2)) // block align
        append(UInt16(16)) // bits per sample
        append("data"); append(UInt32(payload))

        let pcm = [Int16](unsafeUninitializedCapacity: samples.count) { output, initialized in
            samples.withUnsafeBufferPointer { input in
                for index in input.indices {
                    output.initializeElement(at: index, to: quantize(input[index]).littleEndian)
                }
            }
            initialized = samples.count
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
