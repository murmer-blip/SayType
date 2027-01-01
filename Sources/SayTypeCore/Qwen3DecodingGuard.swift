import Foundation

/// A repeating token tail: `tokens[i] == tokens[i - period]` for every `i >= start + period`.
public struct Qwen3RepetitionLoop: Equatable, Sendable {
    public let start: Int
    public let period: Int
    /// Prefix length that retains exactly one copy of the repeated pattern.
    public var keepCount: Int { start + period }

    public init(start: Int, period: Int) {
        self.start = start
        self.period = period
    }
}

/// Bounds greedy autoregressive ASR decoding to prevent runaway n-gram repetition loops.
public enum Qwen3DecodingGuard {
    public static let defaultMaxTokensCeiling = 512
    public static let minimumDurationScaledTokens = 64
    public static let tokensPerSecondBudget = 16.0
    public static let tokenHeadroom = 32
    public static let maxPatternPeriod = 64
    // Qwen2 BPE splits digits individually (\p{N}), so allow up to 9 repeated digits (e.g. 1000000000).
    public static let singleTokenMinRepeats = 10
    public static let maxLoopTailOverlap = 8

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

    /// Consecutive copies required before a multi-token pattern counts as a runaway loop.
    /// Short n-grams recur in real speech; a verbatim clause of 16+ tokens three times does not.
    @inline(__always)
    public static func requiredRepeats(forPeriod period: Int) -> Int {
        switch period {
        case ...1: singleTokenMinRepeats
        case 2...7: 5
        case 8...15: 4
        default: 3
        }
    }

    public static func detectRepetitionLoop(
        in tokenIds: [Int],
        maxPeriod: Int = maxPatternPeriod,
        singleTokenMinRepeats: Int = singleTokenMinRepeats,
        multiTokenMinRepeats: Int? = nil
    ) -> Qwen3RepetitionLoop? {
        let count = tokenIds.count
        guard count >= 2, maxPeriod >= 1 else { return nil }
        let upperPeriod = min(maxPeriod, count / 2)

        return tokenIds.withUnsafeBufferPointer { tokens -> Qwen3RepetitionLoop? in
            let last = tokens[count - 1]
            for period in 1...upperPeriod {
                // Almost every non-loop period is rejected by this single comparison.
                guard tokens[count - 1 - period] == last else { continue }

                let repeats = period == 1
                    ? singleTokenMinRepeats
                    : (multiTokenMinRepeats ?? requiredRepeats(forPeriod: period))
                guard repeats >= 2, period <= count / repeats else { continue }

                let firstCompared = count - period * repeats + period
                var index = count - 2
                while index >= firstCompared, tokens[index] == tokens[index - period] {
                    index -= 1
                }
                guard index < firstCompared else { continue }

                // A run of one token is governed only by singleTokenMinRepeats.
                if period > 1, tokens[(count - period)..<count].allSatisfy({ $0 == last }) {
                    continue
                }

                var start = firstCompared - period
                while start > 0, tokens[start - 1] == tokens[start - 1 + period] {
                    start -= 1
                }
                return Qwen3RepetitionLoop(start: start, period: period)
            }
            return nil
        }
    }

    /// Prefix length to keep (retaining a single copy of the pattern) when a loop is detected.
    public static func repetitionLoopTrimCount(
        in tokenIds: [Int],
        maxPeriod: Int = maxPatternPeriod,
        singleTokenMinRepeats: Int = singleTokenMinRepeats,
        multiTokenMinRepeats: Int? = nil
    ) -> Int? {
        detectRepetitionLoop(
            in: tokenIds,
            maxPeriod: maxPeriod,
            singleTokenMinRepeats: singleTokenMinRepeats,
            multiTokenMinRepeats: multiTokenMinRepeats
        )?.keepCount
    }

    /// Number of leading tokens to keep so the transcript ends after one clean copy of the loop.
    ///
    /// Token-exact loops rarely start on the sentence boundary. The first word of a transcript has
    /// no leading space ("I") while later copies do (" I"), so the kept copy would end in a stray
    /// " I". Conversely, if the sentence before the loop shares its ending with the looped sentence,
    /// whether only "." or several tokens such as " the shop.", detection starts the loop at that
    /// earlier ending and the kept copy would lose its own. The same tokens follow the cut, so the
    /// copy is extended through the next sentence end. Runs once after detection, never per decode step.
    public static func trimmedTokenCount(
        for loop: Qwen3RepetitionLoop,
        in tokenIds: [Int],
        decode: ([Int]) -> String
    ) -> Int {
        let keep = loop.keepCount
        guard loop.start > 0, loop.period > 1, keep <= tokenIds.count else { return keep }

        let head = decode(Array(tokenIds[max(0, loop.start - 2 * maxLoopTailOverlap)..<loop.start]))
        var overlap = 0
        for length in 1...min(maxLoopTailOverlap, loop.period - 1) {
            let tail = decode(Array(tokenIds[(keep - length)..<keep]))
            guard tail.first?.isWhitespace == true else { continue }
            let word = tail.drop(while: \.isWhitespace)
            guard !word.isEmpty, head.hasSuffix(word) else { continue }
            if let before = head.dropLast(word.count).last, before.isLetter || before.isNumber { continue }
            overlap = length
        }
        if overlap > 0 { return keep - overlap }

        func isSentenceEnd(_ index: Int) -> Bool {
            let text = decode([tokenIds[index]])
            guard !text.isEmpty, text.allSatisfy({ ".?!。？！".contains($0) }) else { return false }
            // "3.5" and "SayType.log" split at the ".". Only ASCII continues them: Chinese text can
            // directly follow a full stop, and `isNumber` is also true for numerals such as "三".
            guard text.last == ".", index + 1 < tokenIds.count,
                  let next = decode([tokenIds[index + 1]]).first else { return true }
            return !(next.isASCII && (next.isNumber || next.isLetter))
        }
        // If the loop opens the transcript or follows a finished sentence, no earlier text lent it an
        // ending, and the next sentence end would belong to the second copy.
        guard !head.hasSuffix("<asr_text>"), !isSentenceEnd(keep - 1), !isSentenceEnd(loop.start - 1) else {
            return keep
        }
        let searchEnd = min(tokenIds.count, keep + min(maxLoopTailOverlap, loop.period - 1))
        return (keep..<searchEnd).first(where: isSentenceEnd).map { $0 + 1 } ?? keep
    }
}
