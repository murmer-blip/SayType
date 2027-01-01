import SayTypeCore

enum TranscriptAssemblerChecks {
    private static let hintsOnly = DomainVocabulary(terms: [
        .init(text: "PyTorch", hints: ["pie torch", "派火炬"]),
    ])
    private static let english = DomainVocabulary(terms: [
        .init(text: "PyTorch", replacements: ["pie torch"]),
    ])
    private static let chinese = DomainVocabulary(terms: [
        .init(text: "PyTorch", replacements: ["派火炬"]),
    ])
    private static let combined = DomainVocabulary(terms: [
        .init(text: "PyTorch", replacements: ["pie torch", "派火炬"]),
        .init(text: "kube", replacements: ["cube"]),
    ])

    static func run() {
        checkMaxReplacementWordCount()
        checkWordCountFollowsTerms()
        checkHintsOnlyReleasesExactTextAtOnce()
        checkPhraseSplitAcrossSegments()
        checkPhraseInsideOneSegmentIsNotSplit()
        checkCJKPhraseSplitAcrossSegments()
        checkHeldWordIsReleasedOnlyByRemaining()
        checkSingleWordRuleReleasesAtOnce()
        checkRemainingIncludesVolatileText()
        checkRemainingAndResetLeaveNothing()
        checkJoinedDeltasMatchWholeRewrite()
        checkAcceptOnlyTextIsUnchanged()
    }

    // A1, A2
    private static func checkMaxReplacementWordCount() {
        expect(DomainVocabulary().maxReplacementWordCount == 0)
        expect(hintsOnly.maxReplacementWordCount == 0)

        expect(english.maxReplacementWordCount == 2)
        expect(chinese.maxReplacementWordCount == 3)
        // A single CJK character is rejected as a phrase, so it has no rule to count.
        expect(wordCount(of: "火") == 0)
        expect(wordCount(of: "") == 0)

        expect(combined.maxReplacementWordCount == 3)
        expect(wordCount(of: "cube") == 1)
        expect(wordCount(of: "  pie \t torch ") == 2)
        expect(wordCount(of: "用pie torch") == 3)
        expect(wordCount(of: "pie火炬torch") == 4)
    }

    // A3
    private static func checkWordCountFollowsTerms() {
        var vocabulary = DomainVocabulary()
        vocabulary.terms = english.terms
        expect(vocabulary.maxReplacementWordCount == 2)
        vocabulary.terms.append(contentsOf: chinese.terms)
        expect(vocabulary.maxReplacementWordCount == 3)
        vocabulary.terms = hintsOnly.terms
        expect(vocabulary.maxReplacementWordCount == 0)
    }

    // A4
    private static func checkHintsOnlyReleasesExactTextAtOnce() {
        for vocabulary in [DomainVocabulary(), hintsOnly] {
            var assembler = TranscriptAssembler()
            for segment in [" Hello.\n\n", "\tNext "] {
                assembler.appendFinalSegment(segment)
                expect(isExactly(assembler.drainReleasableDelta(vocabulary: vocabulary), segment))
                expect(assembler.drainReleasableDelta(vocabulary: vocabulary) == "")
            }
            expect(assembler.drainRemaining(vocabulary: vocabulary) == "")
            expect(isExactly(assembler.text, " Hello.\n\n\tNext "))
        }
    }

    // A5
    private static func checkPhraseSplitAcrossSegments() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("I use pie")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "I use ")
        assembler.appendFinalSegment(" torch daily")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "PyTorch ")
        expect(assembler.drainRemaining(vocabulary: english) == "daily")
        expect(assembler.text == "I use pie torch daily")
    }

    // A6
    private static func checkPhraseInsideOneSegmentIsNotSplit() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("say pie torch")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "say ")
        expect(assembler.drainRemaining(vocabulary: english) == "PyTorch")

        // No cut is safe when the phrase is all there is.
        assembler.reset()
        assembler.appendFinalSegment("pie torch")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "")
        expect(assembler.drainRemaining(vocabulary: english) == "PyTorch")
    }

    // A7
    private static func checkCJKPhraseSplitAcrossSegments() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("我用派")
        expect(assembler.drainReleasableDelta(vocabulary: chinese) == "我")
        assembler.appendFinalSegment("火炬训练")
        expect(assembler.drainReleasableDelta(vocabulary: chinese) == "用PyTorch")
        expect(assembler.drainRemaining(vocabulary: chinese) == "训练")
    }

    // A8
    private static func checkHeldWordIsReleasedOnlyByRemaining() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("pie")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "")
        expect(assembler.drainRemaining(vocabulary: english) == "pie")
    }

    // A9
    private static func checkSingleWordRuleReleasesAtOnce() {
        let vocabulary = DomainVocabulary(terms: [.init(text: "kube", replacements: ["cube"])])
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("run cube")
        expect(assembler.drainReleasableDelta(vocabulary: vocabulary) == "run kube")
        expect(assembler.drainRemaining(vocabulary: vocabulary) == "")
    }

    // A10
    private static func checkRemainingIncludesVolatileText() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("I use pie")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "I use ")
        assembler.accept(text: " torch now", isFinal: false)
        // Volatile text can still change, so it is never released early.
        expect(assembler.drainReleasableDelta(vocabulary: english) == "")
        expect(assembler.drainRemaining(vocabulary: english) == "PyTorch now")

        // A final segment replaces the volatile text it came from.
        assembler.reset()
        assembler.accept(text: "stale", isFinal: false)
        assembler.appendFinalSegment("fresh")
        expect(assembler.drainRemaining(vocabulary: english) == "fresh")
    }

    // A11
    private static func checkRemainingAndResetLeaveNothing() {
        var assembler = TranscriptAssembler()
        assembler.appendFinalSegment("say pie")
        assembler.accept(text: " torch", isFinal: false)
        expect(assembler.drainRemaining(vocabulary: english) == "say PyTorch")
        expect(assembler.drainRemaining(vocabulary: english) == "")
        expect(assembler.drainReleasableDelta(vocabulary: english) == "")

        assembler.appendFinalSegment("say pie")
        assembler.accept(text: " torch", isFinal: false)
        assembler.reset()
        expect(assembler.drainReleasableDelta(vocabulary: english) == "")
        expect(assembler.drainRemaining(vocabulary: english) == "")
        expect(assembler == TranscriptAssembler())
    }

    // A12
    private static func checkJoinedDeltasMatchWholeRewrite() {
        let transcript = " I use pie torch daily.\n\nRun cube, then pie  torch!\t"
            + "我用派火炬训练 pie\u{00A0}torch模型\r\n派火炬派火炬 pie\ttorch pie torch pie torch 好 \n"
        let segments = splitAtWordBoundaries(transcript)
        expect(segments.joined() == transcript)
        expect(segments.count > 30)

        for vocabulary in [DomainVocabulary(), hintsOnly, english, chinese, combined] {
            let expected = vocabulary.rewrite(transcript)
            expect(isExactly(joinedDeltas(of: segments, vocabulary: vocabulary), expected))
            expect(isExactly(joinedDeltas(of: [transcript], vocabulary: vocabulary), expected))
            for boundary in 1..<segments.count {
                let halves = [segments[..<boundary].joined(), segments[boundary...].joined()]
                expect(isExactly(joinedDeltas(of: halves, vocabulary: vocabulary), expected))
            }
        }

        // The comparison proves nothing unless both kinds of phrase were replaced.
        let rewritten = combined.rewrite(transcript)
        expect(rewritten.hasPrefix(" I use PyTorch daily.\n\nRun kube, then PyTorch!\t我用PyTorch训练 PyTorch模型\r\n"))
        expect(rewritten.hasSuffix("PyTorchPyTorch pie\ttorch PyTorch PyTorch 好 \n"))
    }

    // A13
    private static func checkAcceptOnlyTextIsUnchanged() {
        var assembler = TranscriptAssembler()
        assembler.accept(text: "hello wor", isFinal: false)
        expect(assembler.text == "hello wor")
        assembler.accept(text: "hello world", isFinal: false)
        expect(assembler.text == "hello world")
        assembler.accept(text: "hello world", isFinal: true)
        expect(assembler.text == "hello world")
        assembler.accept(text: " from say type", isFinal: false)
        expect(assembler.text == "hello world from say type")

        for input in ["\nFirst.\n\nSecond.\n", "A\tB  C", "\n\n", " 🇹🇼 😃 😂 ", "中文没有空格"] {
            assembler.reset()
            assembler.accept(text: input, isFinal: false)
            expect(isExactly(assembler.text, input))
            assembler.accept(text: input, isFinal: true)
            expect(isExactly(assembler.text, input))
        }

        assembler.reset()
        for segment in ["First.", "\n\n", "Second", ".", "\n", "🇹🇼", " 😃", " 😂", "\t", "中文", "没有空格"] {
            assembler.accept(text: segment, isFinal: true)
        }
        expect(assembler.text == "First.\n\nSecond.\n🇹🇼 😃 😂\t中文没有空格")
        assembler.accept(text: "stale", isFinal: false)
        assembler.accept(text: "", isFinal: true)
        expect(assembler.text == "First.\n\nSecond.\n🇹🇼 😃 😂\t中文没有空格")
        // Finals passed to `accept` are not queued for live typing.
        expect(assembler.drainReleasableDelta(vocabulary: DomainVocabulary()) == "")
        assembler.reset()
        expect(assembler.text.isEmpty)
    }

    private static func wordCount(of phrase: String) -> Int {
        DomainVocabulary(terms: [.init(text: "Term", replacements: [phrase])]).maxReplacementWordCount
    }

    /// Swift equality ignores normalization differences, so compare the bytes.
    private static func isExactly(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private static func joinedDeltas(of segments: [String], vocabulary: DomainVocabulary) -> String {
        var assembler = TranscriptAssembler()
        var joined = ""
        for segment in segments {
            assembler.appendFinalSegment(segment)
            joined += assembler.drainReleasableDelta(vocabulary: vocabulary)
        }
        return joined + assembler.drainRemaining(vocabulary: vocabulary)
    }

    /// Splits before and after each whitespace character and around each Chinese character.
    private static func splitAtWordBoundaries(_ text: String) -> [String] {
        func standsAlone(_ character: Character) -> Bool {
            character.isWhitespace || ("\u{4E00}"..."\u{9FFF}").contains(character)
        }
        var segments: [String] = []
        var previousStandsAlone = true
        for character in text {
            let currentStandsAlone = standsAlone(character)
            if previousStandsAlone || currentStandsAlone {
                segments.append(String(character))
            } else {
                segments[segments.count - 1].append(character)
            }
            previousStandsAlone = currentStandsAlone
        }
        return segments
    }
}
