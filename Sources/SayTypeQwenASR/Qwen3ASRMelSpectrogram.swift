import Foundation
import MLX

/// Exact Whisper-compatible log-mel spectrogram extractor and audio chunker for Qwen3-ASR.
public final class Qwen3ASRMelSpectrogram: @unchecked Sendable {
    public static let sampleRate: Int = 16_000
    public static let nFFT: Int = 400
    public static let hopLength: Int = 160
    public static let nMels: Int = 128
    public static let minimumDurationSeconds: Double = 0.3
    public static let minimumRMS: Float = 0.002

    private let hannWindow: MLXArray
    private let melFilterBank: MLXArray

    public init() {
        // Periodic Hann window: 0.5 * (1 - cos(2*pi*k / nFFT)) for k = 0..<nFFT
        let n = Self.nFFT
        var windowValues = [Float](repeating: 0, count: n)
        for k in 0..<n {
            let v = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(k) / Double(n)))
            windowValues[k] = Float(v)
        }
        let window = MLXArray(windowValues)
        let filters = Self.buildSlaneyMelFilterBank(
            numFrequencyBins: n / 2 + 1,
            numMelFilters: Self.nMels,
            minFrequency: 0.0,
            maxFrequency: Double(Self.sampleRate) / 2.0,
            samplingRate: Double(Self.sampleRate)
        )
        eval(window, filters)
        self.hannWindow = window
        self.melFilterBank = filters
    }

    public static func rmsEnergy(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }

    public static func isSilenceOrTooShort(
        _ samples: [Float],
        sampleRate: Int = sampleRate,
        minDurationSeconds: Double = minimumDurationSeconds,
        minRMS: Float = minimumRMS
    ) -> Bool {
        let duration = Double(samples.count) / Double(sampleRate)
        if duration < minDurationSeconds {
            return true
        }
        return rmsEnergy(of: samples) < minRMS
    }

    /// Splits audio longer than `chunkDuration` seconds at low-energy boundaries within ±`searchExpandSeconds`.
    public static func splitAudioIntoChunks(
        _ samples: [Float],
        sampleRate: Int = sampleRate,
        chunkDuration: Double = 60.0,
        minChunkDuration: Double = 1.0,
        searchExpandSeconds: Double = 5.0,
        minWindowMs: Double = 100.0
    ) -> [(samples: [Float], offsetSeconds: Double)] {
        let totalSamples = samples.count
        let totalSec = Double(totalSamples) / Double(sampleRate)
        if totalSec <= chunkDuration {
            return [(samples, 0.0)]
        }

        let maxChunkSamples = max(1, Int(chunkDuration * Double(sampleRate)))
        let minChunkSamples = max(1, Int(minChunkDuration * Double(sampleRate)))
        let searchSamples = max(0, Int(searchExpandSeconds * Double(sampleRate)))
        let windowSamples = max(1, Int(minWindowMs * Double(sampleRate) / 1000.0))

        var chunks: [(samples: [Float], offsetSeconds: Double)] = []
        var startSample = 0

        while startSample < totalSamples {
            let endSample = min(startSample + maxChunkSamples, totalSamples)
            if endSample >= totalSamples {
                var tail = Array(samples[startSample..<totalSamples])
                if tail.count < minChunkSamples {
                    tail.append(contentsOf: repeatElement(Float(0), count: minChunkSamples - tail.count))
                }
                chunks.append((tail, Double(startSample) / Double(sampleRate)))
                break
            }

            let searchStart = max(startSample + minChunkSamples, endSample - searchSamples)
            let searchEnd = min(totalSamples, endSample + searchSamples)
            var cutSample = endSample

            if searchEnd - searchStart > windowSamples {
                var runningSum: Double = 0
                for i in searchStart..<(searchStart + windowSamples) {
                    let v = Double(samples[i])
                    runningSum += v * v
                }
                var bestEnergy = runningSum
                var bestIdx = searchStart + windowSamples / 2

                for i in (searchStart + windowSamples)..<searchEnd {
                    let entering = Double(samples[i])
                    let leaving = Double(samples[i - windowSamples])
                    runningSum += entering * entering - leaving * leaving
                    if runningSum < bestEnergy {
                        bestEnergy = runningSum
                        bestIdx = i - windowSamples + 1 + windowSamples / 2
                    }
                }
                cutSample = bestIdx
            }

            cutSample = max(cutSample, startSample + minChunkSamples)
            cutSample = min(cutSample, totalSamples)

            let chunk = Array(samples[startSample..<cutSample])
            chunks.append((chunk, Double(startSample) / Double(sampleRate)))
            startSample = cutSample
        }

        return chunks
    }

    /// Computes exact Whisper log-mel spectrogram with shape `[1, 128, numFrames]` (Float32),
    /// where `numFrames = samples.count / 160` (last STFT frame dropped, NO 30-second zero padding).
    func extractFeatures(from samples: [Float]) -> MLXArray {
        let numFrames = samples.count / Self.hopLength
        precondition(numFrames > 0, "Audio must contain at least \(Self.hopLength) samples")

        let pad = Self.nFFT / 2
        let padded = reflectPad(samples, pad: pad)
        let paddedArray = MLXArray(padded)

        let frames = asStrided(
            paddedArray,
            [numFrames, Self.nFFT],
            strides: [Self.hopLength, 1]
        )
        let windowed = frames * hannWindow
        let spectrum = MLXFFT.rfft(windowed, axis: -1)
        let powerSpec = abs(spectrum).square() // [numFrames, 201]

        let melSpec = matmul(powerSpec, melFilterBank).transposed(1, 0) // [128, numFrames]
        var logSpec = log10(maximum(melSpec, MLXArray(Float(1e-10))))
        let maxVal = logSpec.max()
        logSpec = maximum(logSpec, maxVal - Float(8.0))
        logSpec = (logSpec + Float(4.0)) / Float(4.0)

        return logSpec.expandedDimensions(axis: 0) // [1, 128, numFrames]
    }

    /// Evaluates and returns the `[128, numFrames]` log-mel spectrogram as row-major `Float` values.
    /// Useful for tensor-level parity tests without requiring callers to import MLX.
    public func extractFeaturesValues(from samples: [Float]) -> (bins: Int, frames: Int, values: [Float]) {
        let features = extractFeatures(from: samples)[0] // [128, numFrames]
        eval(features)
        return (features.dim(0), features.dim(1), features.asArray(Float.self))
    }

    private func reflectPad(_ samples: [Float], pad: Int) -> [Float] {
        let n = samples.count
        var out = [Float](repeating: 0, count: n + 2 * pad)
        if n == 1 {
            for i in 0..<out.count { out[i] = samples[0] }
            return out
        }

        @inline(__always)
        func reflectIndex(_ raw: Int) -> Int {
            let period = 2 * (n - 1)
            var idx = raw % period
            if idx < 0 { idx += period }
            if idx >= n { idx = period - idx }
            return idx
        }

        for i in 0..<pad {
            out[i] = samples[reflectIndex(pad - i)]
        }
        out.replaceSubrange(pad..<(pad + n), with: samples)
        for i in 0..<pad {
            out[pad + n + i] = samples[reflectIndex(n - 2 - i)]
        }
        return out
    }

    private static func hertzToMelSlaney(_ freq: Double) -> Double {
        let minLogHertz = 1000.0
        let minLogMel = 15.0
        let logStep = 27.0 / log(6.4)
        if freq >= minLogHertz {
            return minLogMel + log(freq / minLogHertz) * logStep
        }
        return 3.0 * freq / 200.0
    }

    private static func melToHertzSlaney(_ mel: Double) -> Double {
        let minLogHertz = 1000.0
        let minLogMel = 15.0
        let logStep = log(6.4) / 27.0
        if mel >= minLogMel {
            return minLogHertz * exp(logStep * (mel - minLogMel))
        }
        return 200.0 * mel / 3.0
    }

    /// Builds Slaney-scale, Slaney-area-normalized triangular mel filter bank with shape `[numFrequencyBins, numMelFilters]`.
    private static func buildSlaneyMelFilterBank(
        numFrequencyBins: Int,
        numMelFilters: Int,
        minFrequency: Double,
        maxFrequency: Double,
        samplingRate: Double
    ) -> MLXArray {
        let fftFreqs: [Double] = (0..<numFrequencyBins).map { i in
            Double(i) * (samplingRate / 2.0) / Double(numFrequencyBins - 1)
        }
        let melMin = hertzToMelSlaney(minFrequency)
        let melMax = hertzToMelSlaney(maxFrequency)
        let numPoints = numMelFilters + 2
        let filterFreqs: [Double] = (0..<numPoints).map { i in
            let mel = melMin + (melMax - melMin) * Double(i) / Double(numPoints - 1)
            return melToHertzSlaney(mel)
        }

        var weights = [Float](repeating: 0, count: numFrequencyBins * numMelFilters)
        for m in 0..<numMelFilters {
            let fLeft = filterFreqs[m]
            let fCenter = filterFreqs[m + 1]
            let fRight = filterFreqs[m + 2]
            let enorm = 2.0 / (fRight - fLeft)

            for k in 0..<numFrequencyBins {
                let freq = fftFreqs[k]
                let downSlope = (freq - fLeft) / (fCenter - fLeft)
                let upSlope = (fRight - freq) / (fRight - fCenter)
                let w = max(0.0, min(downSlope, upSlope)) * enorm
                weights[k * numMelFilters + m] = Float(w)
            }
        }

        return MLXArray(weights, [numFrequencyBins, numMelFilters])
    }
}
