import Foundation

/// Bounds greedy autoregressive ASR decoding to prevent runaway n-gram repetition loops.
public enum Qwen3DecodingGuard {
    public static let defaultMaxTokensCeiling = 512
    public static let minimumDurationScaledTokens = 64
    public static let tokensPerSecondBudget = 16.0
    public static let tokenHeadroom = 32
    public static let maxPatternPeriod = 12
    // Qwen2 BPE splits digits individually (\p{N}), so allow up to 9 repeated digits (e.g. 1000000000).
    public static let singleTokenMinRepeats = 10
    public static let multiTokenMinRepeats = 5

    /// Scales the decode token limit conservatively to audio duration while respecting `ceiling`.
    public static func effectiveMaxTokens(
        forAudioDurationSeconds durationSeconds: Double,
        ceiling: Int = defaultMaxTokensCeiling
    ) -> Int {
        guard ceiling > 0 else { return 0 }
        let safeDuration = durationSeconds.isFinite ? max(0.0, durationSeconds) : 0.0
        let rawBudget = ceil(safeDuration * tokensPerSecondBudget) + Double(tokenHeadroom)
        if !rawBudget.isFinite || rawBudget >= Double(ceiling) {
            return ceiling
        }
        let scaled = max(minimumDurationScaledTokens, Int(rawBudget))
        return min(ceiling, scaled)
    }

    /// Detects a repeating tail pattern of period `1...maxPatternPeriod` in `tokenIds`.
    /// Returns the prefix length to keep (retaining a single copy of the pattern) when a loop is detected.
    public static func repetitionLoopTrimCount(
        in tokenIds: [Int],
        maxPeriod: Int = maxPatternPeriod,
        singleTokenMinRepeats: Int = singleTokenMinRepeats,
        multiTokenMinRepeats: Int = multiTokenMinRepeats
    ) -> Int? {
        let count = tokenIds.count
        guard count >= 2, maxPeriod >= 1 else {
            return nil
        }

        let upperPeriod = min(maxPeriod, count / 2)
        guard upperPeriod >= 1 else { return nil }

        for period in 1...upperPeriod {
            let requiredRepeats = period == 1 ? singleTokenMinRepeats : multiTokenMinRepeats
            guard requiredRepeats >= 2, period <= count / requiredRepeats else { continue }
            let windowLength = period * requiredRepeats
            let baseStart = count - windowLength
            if period > 1,
               (1..<period).allSatisfy({ tokenIds[baseStart + $0] == tokenIds[baseStart] }) {
                continue
            }

            var matches = true
            for offset in period..<windowLength {
                if tokenIds[baseStart + offset] != tokenIds[baseStart + (offset % period)] {
                    matches = false
                    break
                }
            }
            if matches {
                return baseStart + period
            }
        }
        return nil
    }
}
