import SayTypeCore

enum DecodingStatsChecks {
    static func run() {
        checkTotals()
        checkStopReasonSeverity()
        checkLogDescription()
        checkLogSafeLanguage()
    }

    private static func chunk(
        _ stopReason: Qwen3StopReason,
        prompt: Int = 1,
        generated: Int = 1,
        max: Int = 64
    ) -> Qwen3ChunkDecodingStats {
        Qwen3ChunkDecodingStats(
            promptTokens: prompt, generatedTokens: generated, maxTokens: max, stopReason: stopReason
        )
    }

    private static func checkTotals() {
        let chunks = [
            chunk(.eos, prompt: 700, generated: 200, max: 512),
            chunk(.repetitionGuard, prompt: 300, generated: 76, max: 349),
            chunk(.eos, prompt: 85, generated: 0, max: 64),
        ]
        let stats = Qwen3DecodingStats(perChunk: chunks)
        expect(stats.chunks == 3)
        expect(stats.promptTokens == 1_085)
        expect(stats.generatedTokens == 276)
        expect(stats.maxTokens == 925)

        var appended = Qwen3DecodingStats()
        chunks.forEach { appended.append($0) }
        expect(appended == stats)
        expect(appended.perChunk == chunks)
    }

    private static func checkStopReasonSeverity() {
        let ascending: [Qwen3StopReason] = [.eos, .repetitionGuard, .maxTokens]
        expect(Set(ascending) == Set(Qwen3StopReason.allCases))
        expect(ascending.map(\.rawValue) == ["eos", "repetition_guard", "max_tokens"])

        // The worst reason wins at any position, for every ordered triple.
        for (i, first) in ascending.enumerated() {
            expect(Qwen3DecodingStats(perChunk: [chunk(first)]).stopReason == first)
            for (j, second) in ascending.enumerated() {
                for (k, third) in ascending.enumerated() {
                    let stats = Qwen3DecodingStats(perChunk: [chunk(first), chunk(second), chunk(third)])
                    expect(stats.stopReason == ascending[max(i, j, k)])
                }
            }
        }
    }

    private static func checkLogDescription() {
        let empty = Qwen3DecodingStats()
        expect(empty.stopReason == nil)
        expect(empty.logDescription == "chunks=0 promptTok=0 genTok=0 maxTok=0 stopReason=none")

        let single = Qwen3DecodingStats(perChunk: [chunk(.eos, prompt: 89, generated: 27, max: 124)])
        expect(single.logDescription == "chunks=1 promptTok=89 genTok=27 maxTok=124 stopReason=eos")

        let multiple = Qwen3DecodingStats(perChunk: [
            chunk(.repetitionGuard, prompt: 700, generated: 76, max: 512),
            chunk(.maxTokens, prompt: 300, generated: 349, max: 349),
            chunk(.eos, prompt: 85, generated: 12, max: 64),
        ])
        expect(
            multiple.logDescription
                == "chunks=3 promptTok=1085 genTok=437 maxTok=925 stopReason=max_tokens chunkStops=repetition_guard,max_tokens,eos"
        )
    }

    private static func checkLogSafeLanguage() {
        expect(Qwen3DecodingStats.logSafeLanguage(nil) == "unknown")
        let supported = [
            "Chinese", "English", "Cantonese", "Arabic", "German", "French", "Spanish", "Portuguese",
            "Indonesian", "Italian", "Korean", "Russian", "Thai", "Vietnamese", "Japanese", "Turkish",
            "Hindi", "Malay", "Dutch", "Swedish", "Danish", "Finnish", "Polish", "Czech", "Filipino",
            "Persian", "Greek", "Romanian", "Hungarian", "Macedonian",
        ]
        for language in supported {
            expect(Qwen3DecodingStats.logSafeLanguage(language) == language)
        }

        // Anything else may be transcript text and must not be echoed.
        for unsafe in [
            "some transcript words", "", " ", "english", " English", "English ", "English\n",
            "English some transcript words", "Chinese,English", "<asr_text>", "None",
        ] {
            expect(Qwen3DecodingStats.logSafeLanguage(unsafe) == "other")
        }
    }
}
