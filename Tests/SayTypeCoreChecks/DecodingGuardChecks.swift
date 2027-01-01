import SayTypeCore

enum DecodingGuardChecks {
    static func run() {
        checkBudgetAndBasicLoops()
        checkEveryPeriodFiresExactlyOnTime()
        checkSentenceLoopStopsEarly()
        checkTrimmedTokenCount()
        checkLegitimateRepetitionIsKept()
        checkThresholdEdgeCases()
        checkAgainstBruteForceReference()
    }

    private static func checkBudgetAndBasicLoops() {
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

        // Periods on both sides of the former maximum of 12 trigger
        let period12 = Array(1...12)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period12, count: 5).flatMap { $0 }) == 12)
        let period13 = Array(1...13)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period13, count: 5).flatMap { $0 }) == 13)

        // Pattern interrupted by a new token at the end must NOT trigger
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop + [999]) == nil)

        // Large caller-supplied repeat thresholds must not overflow or let period>=2 bypass singleTokenMinRepeats
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop, singleTokenMinRepeats: .max, multiTokenMinRepeats: .max) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: 42, count: 10), singleTokenMinRepeats: 12) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1] + Array(repeating: 0, count: 8), multiTokenMinRepeats: 4) == nil)
    }

    // MARK: - Periods

    /// Written out independently of the implementation so a changed threshold fails here.
    private static func expectedRepeats(forPeriod period: Int) -> Int {
        if period == 1 { return 10 }
        if period <= 7 { return 5 }
        if period <= 15 { return 4 }
        return 3
    }

    private static func repeated(_ pattern: [Int], _ count: Int) -> [Int] {
        Array(repeating: pattern, count: count).flatMap { $0 }
    }

    /// Feeds tokens one at a time, as the decoder does, and returns the first detection.
    private static func firstDetection(in tokens: [Int]) -> (length: Int, loop: Qwen3RepetitionLoop)? {
        var generated: [Int] = []
        for token in tokens {
            generated.append(token)
            if let loop = Qwen3DecodingGuard.detectRepetitionLoop(in: generated) {
                return (generated.count, loop)
            }
        }
        return nil
    }

    private static func checkEveryPeriodFiresExactlyOnTime() {
        expect(Qwen3DecodingGuard.maxPatternPeriod == 64)
        for start in [0, 3] {
            let prefix = (0..<start).map { 9_000 + $0 }
            for period in 1...64 {
                let repeats = expectedRepeats(forPeriod: period)
                expect(Qwen3DecodingGuard.requiredRepeats(forPeriod: period) == repeats)
                let tokens = prefix + repeated(Array(1...period), repeats + 1)
                let firingLength = start + period * repeats

                // The first detection is at the exact length, so no shorter prefix fired.
                let detection = firstDetection(in: tokens)
                expect(detection?.length == firingLength)
                expect(detection?.loop == Qwen3RepetitionLoop(start: start, period: period))
                expect(detection?.loop.keepCount == start + period)
                expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(tokens.prefix(firingLength - 1))) == nil)
                expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(tokens.prefix(firingLength))) == start + period)

                // Detecting late, in the middle of a copy, reports the same loop.
                for length in firingLength...tokens.count {
                    expect(
                        Qwen3DecodingGuard.detectRepetitionLoop(in: Array(tokens.prefix(length)))
                            == Qwen3RepetitionLoop(start: start, period: period)
                    )
                }
            }
        }

        expect(firstDetection(in: repeated(Array(1...65), 8)) == nil)
    }

    // MARK: - Runaway sentence regression

    private static func checkSentenceLoopStopsEarly() {
        // The opening word has no leading space, so its token differs from every later copy.
        let prefix = [901, 902, 903]
        let sentenceTail = Array(2...24)
        let runaway = prefix + [500] + sentenceTail + repeated([1] + sentenceTail, 30)
        let budget = Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 26.47)
        expect(budget == 456)

        let detection = firstDetection(in: Array(runaway.prefix(budget)))
        expect(detection != nil)
        guard let detection else { return }
        expect(detection.length <= 76)
        expect(detection.loop == Qwen3RepetitionLoop(start: 4, period: 24))

        var pieces = [901: "language", 902: " English", 903: "<asr_text>", 500: "I", 1: " I", 24: "."]
        for token in 2...23 { pieces[token] = " w\(token)" }
        let generated = Array(runaway.prefix(detection.length))
        let keep = Qwen3DecodingGuard.trimmedTokenCount(for: detection.loop, in: generated) { decode($0, pieces) }
        expect(Array(generated.prefix(keep)) == prefix + [500] + sentenceTail)
    }

    // MARK: - Cut point

    private static func decode(_ tokens: [Int], _ pieces: [Int: String]) -> String {
        tokens.map { pieces[$0] ?? "?" }.joined()
    }

    /// Streams `words` (one token per distinct string) until a loop is found and returns the kept text.
    private static func keptText(_ words: [String]) -> (exact: String, trimmed: String)? {
        var ids: [String: Int] = [:]
        var pieces: [Int: String] = [:]
        let tokens = words.map { word -> Int in
            if let id = ids[word] { return id }
            let id = ids.count + 1
            ids[word] = id
            pieces[id] = word
            return id
        }
        guard let detection = firstDetection(in: tokens) else { return nil }
        let generated = Array(tokens.prefix(detection.length))
        let keep = Qwen3DecodingGuard.trimmedTokenCount(for: detection.loop, in: generated) { decode($0, pieces) }
        return (decode(Array(generated.prefix(detection.loop.keepCount)), pieces), decode(Array(generated.prefix(keep)), pieces))
    }

    private static func words(_ first: [String], _ copy: [String], copies: Int = 6) -> [String] {
        first + Array(repeating: copy, count: copies).flatMap { $0 }
    }

    private static func checkTrimmedTokenCount() {
        // Stray first word: "I" opens the transcript, " I" opens every later copy.
        let stray = keptText(words(["I", " know", " what", " next", "."], [" I", " know", " what", " next", "."]))
        expect(stray?.exact == "I know what next. I")
        expect(stray?.trimmed == "I know what next.")

        // Lost full stop: the text before the loop ends in the same "." as the loop.
        let fullStop = keptText(words(["Okay", "."], [" Go", " to", " the", " shop", "."]))
        expect(fullStop?.exact == "Okay. Go to the shop")
        expect(fullStop?.trimmed == "Okay. Go to the shop.")

        // The sentence before the loop shares several closing tokens with the looped sentence.
        let sharedEnding = keptText(words(["We", " like", " the", " shop", "."], [" I", " went", " to", " the", " shop", "."]))
        expect(sharedEnding?.exact == "We like the shop. I went to")
        expect(sharedEnding?.trimmed == "We like the shop. I went to the shop.")
        let chineseSharedEnding = keptText(words(["我", "喜欢", "你", "。"], ["他", "也", "喜欢", "你", "。"]))
        expect(chineseSharedEnding?.exact == "我喜欢你。他也")
        expect(chineseSharedEnding?.trimmed == "我喜欢你。他也喜欢你。")

        // The shortest multi-token loop can only lose a single closing token.
        let shortestLoop = keptText(words(["Okay", "."], [" Go", "."]))
        expect(shortestLoop?.exact == "Okay. Go")
        expect(shortestLoop?.trimmed == "Okay. Go.")

        // A "." inside a number, address, or file name is not a sentence end.
        let decimalList = keptText(words(["It", "'s"], [" ", "3", ".", "5", ","]))
        expect(decimalList?.exact == "It's 3.5,")
        expect(decimalList?.trimmed == decimalList?.exact)
        let addressList = keptText(words(["So"], [" ", "1", "9", "2", ".", "1", "6", "8", ".", "1", ".", "1", ","]))
        expect(addressList?.exact == "So 192.168.1.1,")
        expect(addressList?.trimmed == addressList?.exact)
        let chineseDecimalList = keptText(words(["大概", "是"], ["3", ".", "5", "，"]))
        expect(chineseDecimalList?.exact == "大概是3.5，")
        expect(chineseDecimalList?.trimmed == chineseDecimalList?.exact)
        let fileNameList = keptText(words(["Open"], [" Say", "Type", ".", "log", ","]))
        expect(fileNameList?.exact == "Open SayType.log,")
        expect(fileNameList?.trimmed == fileNameList?.exact)

        // The search passes over the decimal point to reach the shared full stop.
        let sharedDecimalEnding = keptText(words(
            ["That", " costs", " ", "3", ".", "5", " million", "."],
            [" It", " costs", " ", "3", ".", "5", " million", "."]
        ))
        expect(sharedDecimalEnding?.exact == "That costs 3.5 million. It")
        expect(sharedDecimalEnding?.trimmed == "That costs 3.5 million. It costs 3.5 million.")

        // Chinese has no space after ".", so Chinese text, including numerals, still follows a sentence end.
        let stopBeforeChinese = keptText(words(["Okay", "."], ["我", "走", "了", "."]))
        expect(stopBeforeChinese?.exact == "Okay.我走了")
        expect(stopBeforeChinese?.trimmed == "Okay.我走了.")
        let stopBeforeChineseNumeral = keptText(words(["Okay", "."], ["三", "个", "人", "."]))
        expect(stopBeforeChineseNumeral?.exact == "Okay.三个人")
        expect(stopBeforeChineseNumeral?.trimmed == "Okay.三个人.")

        // A kept copy that already ends a sentence gains no second mark.
        let alreadyEnded = keptText(words(["Okay", "."], [" Go", " now", "?", "."]))
        expect(alreadyEnded?.exact == "Okay. Go now?")
        expect(alreadyEnded?.trimmed == "Okay. Go now?")

        // Loops without closing punctuation must not be extended into the second copy.
        let unpunctuated = keptText(words(["Okay", "."], [" Go", " to", " the", " shop"]))
        expect(unpunctuated?.exact == "Okay. Go to the shop")
        expect(unpunctuated?.trimmed == unpunctuated?.exact)
        let punctuatedInside = keptText(words(["Okay", "."], [" Wait", ".", " Go", " now"]))
        expect(punctuatedInside?.exact == "Okay. Wait. Go now")
        expect(punctuatedInside?.trimmed == punctuatedInside?.exact)

        // A loop that opens the transcript has no earlier sentence to share an ending with.
        let opensTranscript = keptText(words(["<asr_text>"], ["是的", "。", "我", "知道", "，"]))
        expect(opensTranscript?.exact == "<asr_text>是的。我知道，")
        expect(opensTranscript?.trimmed == opensTranscript?.exact)

        // Dropping a stray first word must not then extend the copy to the next sentence end.
        let strayUnpunctuated = keptText(words(["I", " wait", ".", " Go", " now"], [" I", " wait", ".", " Go", " now"]))
        expect(strayUnpunctuated?.exact == "I wait. Go now I")
        expect(strayUnpunctuated?.trimmed == "I wait. Go now")

        // The first word splits into different tokens than later copies, in either direction.
        let splitFirst = keptText(words(["K", "ubernetes", " is", " great", "."], [" Kubernetes", " is", " great", "."]))
        expect(splitFirst?.exact == "Kubernetes is great. Kubernetes")
        expect(splitFirst?.trimmed == "Kubernetes is great.")
        let splitLater = keptText(words(["Kubernetes", " is", " great", "."], [" K", "ubernetes", " is", " great", "."]))
        expect(splitLater?.exact == "Kubernetes is great. Kubernetes")
        expect(splitLater?.trimmed == "Kubernetes is great.")

        // A matching suffix inside a longer word is not a repeated word.
        let insideWord = keptText(words(["AI"], [" wins", " again", " I"]))
        expect(insideWord?.exact == "AI wins again I")
        expect(insideWord?.trimmed == insideWord?.exact)

        // Chinese has no leading spaces, so the exact cut is already clean.
        let chinese = keptText(words(["<asr_text>"], ["今天", "天气", "很好", "。"]))
        expect(chinese?.exact == "<asr_text>今天天气很好。")
        expect(chinese?.trimmed == chinese?.exact)
        let chineseWithoutSpaces = keptText(words(["天", "好"], ["今天", "很", "好", "天好"]))
        expect(chineseWithoutSpaces?.exact == "天好今天很好天好")
        expect(chineseWithoutSpaces?.trimmed == chineseWithoutSpaces?.exact)

        // Loops at the very start and single-token loops keep the exact cut without decoding.
        let neverDecode: ([Int]) -> String = { _ in
            expect(false)
            return ""
        }
        expect(Qwen3DecodingGuard.trimmedTokenCount(
            for: Qwen3RepetitionLoop(start: 0, period: 4), in: repeated([1, 2, 3, 4], 5), decode: neverDecode
        ) == 4)
        expect(Qwen3DecodingGuard.trimmedTokenCount(
            for: Qwen3RepetitionLoop(start: 2, period: 1), in: [8, 9] + repeated([1], 10), decode: neverDecode
        ) == 3)

        // Nothing follows the kept copy, so there is no ending to restore.
        expect(Qwen3DecodingGuard.trimmedTokenCount(
            for: Qwen3RepetitionLoop(start: 1, period: 3), in: [1, 2, 3, 4]
        ) { decode($0, [1: "Okay", 2: ".", 3: " Go", 4: " now"]) } == 4)
    }

    // MARK: - False positives

    /// One token per character, matching how the tokenizer splits digits.
    private static func characterTokens(_ text: String) -> [Int] {
        text.unicodeScalars.map { Int($0.value) }
    }

    private static func checkLegitimateRepetitionIsKept() {
        // Checked at every step, because the decoder would stop at the first detection.
        expect(firstDetection(in: characterTokens("1000000000")) == nil)
        expect(firstDetection(in: characterTokens("1,000,000,000,000")) == nil)
        expect(firstDetection(in: characterTokens("4242 4242 4242 4242")) == nil)
        expect(firstDetection(in: [900] + repeated(Array(1...7), 3) + [901]) == nil)
        expect(firstDetection(in: [900] + repeated(Array(1...24), 2) + [901]) == nil)

        // One more group or copy crosses the documented threshold.
        expect(firstDetection(in: characterTokens("1,000,000,000,000,000")) != nil)
        expect(firstDetection(in: characterTokens("4242424242424242")) != nil)
        expect(firstDetection(in: repeated(Array(1...24), 3))?.loop.keepCount == 24)
    }

    private static func checkThresholdEdgeCases() {
        let run = Array(repeating: 42, count: 512)
        // A run of one token must not be reported as a loop of period 2 or more.
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: run, singleTokenMinRepeats: .max) == nil)
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: [7] + run, singleTokenMinRepeats: 1_000) == nil)
        for length in 2...9 {
            expect(Qwen3DecodingGuard.detectRepetitionLoop(in: Array(run.prefix(length))) == nil)
        }

        // Extreme arguments must neither overflow nor trap.
        let loop = repeated(Array(1...24), 20)
        for repeats in [Int.max, Int.max - 1, Int.max / 2, Int.max / 24 + 1] {
            expect(Qwen3DecodingGuard.detectRepetitionLoop(in: loop, multiTokenMinRepeats: repeats) == nil)
            expect(Qwen3DecodingGuard.detectRepetitionLoop(in: run, singleTokenMinRepeats: repeats) == nil)
        }
        for repeats in [Int.min, -1, 0, 1] {
            expect(Qwen3DecodingGuard.detectRepetitionLoop(
                in: loop, singleTokenMinRepeats: repeats, multiTokenMinRepeats: repeats
            ) == nil)
        }
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: loop, maxPeriod: .max)?.period == 24)
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: loop, maxPeriod: 23) == nil)
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: loop, maxPeriod: 0) == nil)
        expect(Qwen3DecodingGuard.detectRepetitionLoop(in: loop, maxPeriod: .min) == nil)
    }

    // MARK: - Reference comparison

    /// Direct transcription of the rule, with no early exits or shared code.
    private static func referenceLoop(in tokens: [Int]) -> Qwen3RepetitionLoop? {
        for period in 1...64 {
            let window = period * expectedRepeats(forPeriod: period)
            guard tokens.count >= window else { continue }
            let tail = Array(tokens.suffix(window))
            let pattern = Array(tail.prefix(period))
            guard tail == repeated(pattern, window / period) else { continue }
            if period > 1, Set(pattern).count == 1 { continue }

            // Earliest start from which every token equals the one a period later.
            let lastMismatch = (0..<(tokens.count - period)).last { tokens[$0] != tokens[$0 + period] }
            return Qwen3RepetitionLoop(start: lastMismatch.map { $0 + 1 } ?? 0, period: period)
        }
        return nil
    }

    /// SplitMix64, so every run checks the same sequences.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func checkAgainstBruteForceReference() {
        var rng = SeededGenerator(state: 0x5A17_7E57)
        func randomTokens(_ length: Int, alphabet: Int) -> [Int] {
            (0..<length).map { _ in Int.random(in: 0..<alphabet, using: &rng) }
        }

        var detected = 0
        var periodsSeen: Set<Int> = []
        let sequenceCount = 10_000
        for _ in 0..<sequenceCount {
            // Small alphabets create accidental repeats; planted loops cover long periods.
            let alphabet = [1, 2, 3, 5, 50].randomElement(using: &rng)!
            var tokens = randomTokens(Int.random(in: 0...40, using: &rng), alphabet: alphabet)
            if Bool.random(using: &rng) {
                let pattern = randomTokens(Int.random(in: 1...70, using: &rng), alphabet: alphabet)
                tokens += repeated(pattern, Int.random(in: 1...11, using: &rng))
                tokens += pattern.prefix(Int.random(in: 0...pattern.count, using: &rng))
            }
            if Int.random(in: 0..<4, using: &rng) == 0, !tokens.isEmpty {
                tokens[Int.random(in: 0..<tokens.count, using: &rng)] = Int.random(in: 0..<alphabet, using: &rng)
            }

            let expected = referenceLoop(in: tokens)
            expect(Qwen3DecodingGuard.detectRepetitionLoop(in: tokens) == expected)
            expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: tokens) == expected?.keepCount)
            if let expected {
                detected += 1
                periodsSeen.insert(expected.period)
            }
        }
        // Guards against a generator that only ever exercises one outcome.
        expect(detected > 1_000 && detected < sequenceCount - 1_000)
        expect(periodsSeen == Set(1...64))
    }
}
