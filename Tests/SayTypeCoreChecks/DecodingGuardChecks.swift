import SayTypeCore

enum DecodingGuardChecks {
    static func run() {
        // Duration-scaled maxTokens: conservative floor, linear scaling, ceiling, warmup, and extreme doubles
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 0.5) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1.0) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 6.0) == 128)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 30.0) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 60.0) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1.0, ceiling: 8) == 8)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 5.0, ceiling: 0) == 0)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 5.0, ceiling: -5) == 0)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: -2.0) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .nan) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .infinity) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: -.infinity) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1e20) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .greatestFiniteMagnitude) == 512)

        // Normal speech / unformatted multi-zero numbers (e.g. 1000000000 -> 9 zeros) must NOT trigger
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: []) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1, 2, 3, 4, 5]) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [10] + Array(repeating: 42, count: 9)) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1, 2, 100, 200, 100, 200, 100, 200, 100, 200]) == nil)

        // Single-token runaway loop (10 consecutive identical tokens) -> keep prefix + 1 copy
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [10, 20] + Array(repeating: 42, count: 10)) == 3)

        // Zero-prefix loop (baseStart == 0)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: [11, 22], count: 5).flatMap { $0 }) == 2)

        // Multi-token runaway loop (e.g. ", finally" repeated 5x after prefix) -> keep prefix + 1 copy
        let prefix = [1, 2, 3, 4, 5]
        let bigramLoop = prefix + Array(repeating: [11, 22], count: 5).flatMap { $0 }
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop) == prefix.count + 2)

        // maxPatternPeriod boundary: period 12 triggers, period 13 does not
        let period12 = Array(1...12)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period12, count: 5).flatMap { $0 }) == 12)
        let period13 = Array(1...13)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period13, count: 5).flatMap { $0 }) == nil)

        // Pattern interrupted by a new token at the end must NOT trigger
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop + [999]) == nil)

        // Large caller-supplied repeat thresholds must not overflow or let period>=2 bypass singleTokenMinRepeats
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop, singleTokenMinRepeats: .max, multiTokenMinRepeats: .max) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: 42, count: 10), singleTokenMinRepeats: 12) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1] + Array(repeating: 0, count: 8), multiTokenMinRepeats: 4) == nil)
    }
}
