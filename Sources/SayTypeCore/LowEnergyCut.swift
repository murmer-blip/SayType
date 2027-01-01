import Foundation

/// Finds a quiet place to cut continuous speech.
public enum LowEnergyCut {
    public static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    /// Offset from the start of `samples` to the centre of the quietest window.
    /// Returns nil when there is no room for the window to move.
    public static func centerOffset(in samples: ArraySlice<Float>, windowSamples: Int) -> Int? {
        guard windowSamples > 0, samples.count > windowSamples else { return nil }
        let base = samples.startIndex
        var energy = 0.0
        for index in base..<(base + windowSamples) {
            let value = Double(samples[index])
            energy += value * value
        }
        var bestEnergy = energy
        var bestOffset = windowSamples / 2
        for index in (base + windowSamples)..<samples.endIndex {
            let entering = Double(samples[index])
            let leaving = Double(samples[index - windowSamples])
            energy += entering * entering - leaving * leaving
            if energy < bestEnergy {
                bestEnergy = energy
                bestOffset = index - base - windowSamples + 1 + windowSamples / 2
            }
        }
        return bestOffset
    }
}
