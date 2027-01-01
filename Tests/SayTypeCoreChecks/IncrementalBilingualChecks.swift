import SayTypeCore

enum IncrementalBilingualChecks {
    private typealias Segment = (text: String, language: String?)

    private static let english = "English"
    private static let chinese = "Chinese"

    static func run() {
        checkSegmentSequences()
        checkVocabularyIsRewritten()
        checkCapsLockPerSegment()
        checkWhitespaceCommandsAcrossSegments()
        checkFormatterStateAcrossSegments()
        checkFormatterFallsBackToTypedText()
        checkBatchParity()
    }

    /// I1 to I11.
    private static func checkSegmentSequences() {
        expect(deltas(parenthesisSegments) == ["See the notes.", " (draft only.", ")"])
        expect(deltas([
            ("你好。", chinese), ("Open parenthesis, 备注。", chinese), ("Close parenthesis.", english),
        ]) == ["你好。", "（备注。", "）"])
        expect(joined([
            ("Hello there.", english), ("New paragraph. Next point.", english),
        ]) == "Hello there.\n\nNext point.")
        expect(joined([
            ("Hello there.", english), ("New paragraph.", english), ("Next point.", english),
        ]) == "Hello there.\n\nNext point.")
        expect(deltas([("Is it done?", english), ("Question mark.", english)]) == ["Is it done?", ""])
        // Typed text is never taken back, so the full stop stays.
        expect(joined([("Is it done.", english), ("Question mark.", english)]) == "Is it done.?")
        expect(joined([
            ("Hello.", english), ("你好。", chinese), ("Bye.", english),
        ]) == "Hello.你好。Bye.")
        expect(joined([("我用API", chinese), ("is fine", chinese)]) == "我用API is fine")
        expect(deltas([("One.", english), ("  ", english), ("Two.", english)]) == ["One.", "", " Two."])
        expect(joined([
            ("He said.", english), ("Open quote, hi.", english), ("Close quote.", english), ("Then left.", english),
        ]) == "He said. \"hi.\" Then left.")
        expect(joined([("hello", english), ("New line", english)]) == "hello New line")
    }

    /// I12.
    private static func checkVocabularyIsRewritten() {
        let vocabulary = DomainVocabulary(terms: [.init(text: "PyTorch", replacements: ["pie torch"])])
        expect(joined([("I use pie torch.", english)], vocabulary: vocabulary) == "I use PyTorch.")
    }

    /// I13.
    private static func checkCapsLockPerSegment() {
        let typed = deltas(parenthesisSegments)
            .map { TranscriptCapitalization.applyingCapsLock(to: $0, enabled: true) }
            .joined()
        expect(typed == "SEE THE NOTES. (DRAFT ONLY.)")
        expect(typed == TranscriptCapitalization.applyingCapsLock(to: joined(parenthesisSegments), enabled: true))
    }

    private static func checkWhitespaceCommandsAcrossSegments() {
        // A comma that was already typed stays.
        expect(joined([("Hello,", english), ("New line.", english), ("Bye.", english)]) == "Hello,\nBye.")
        expect(joined([("Name.", english), ("Tab key.", english), ("Age.", english)]) == "Name.\tAge.")
        // Surrounding whitespace comes from the model, not from a command.
        expect(joined([(" One. \n", english), ("\n Two. ", english)]) == "One. Two.")
    }

    private static func checkFormatterStateAcrossSegments() {
        var state = SpokenCommandFormatter.SessionState()
        expect(state == SpokenCommandFormatter.SessionState())

        // Nested brackets close with the width they were opened with.
        expect(SpokenCommandFormatter.format("左括号，a，open bracket，b", state: &state) == "（a [b")
        expect(state.openParenFullWidthStack == [true])
        state.lastEmittedCharacter = "."
        expect(SpokenCommandFormatter.format("Open parenthesis, c, close parenthesis.", state: &state) == "(c)")
        expect(state.openParenFullWidthStack == [true])
        expect(state.endedWithBoundaryCommand)
        expect(SpokenCommandFormatter.format("Close parenthesis.", state: &state) == "）")
        expect(state.openParenFullWidthStack.isEmpty)

        // Only a closing bracket is not clause punctuation, so the flag carries the boundary.
        state.lastEmittedCharacter = ")"
        expect(SpokenCommandFormatter.format("New line", state: &state) == "\n")
        expect(state.endedWithBoundaryCommand)

        // Segments without a command must clear the flag.
        expect(SpokenCommandFormatter.format("hello", state: &state) == "hello")
        expect(!state.endedWithBoundaryCommand)
        state.lastEmittedCharacter = "o"
        expect(SpokenCommandFormatter.format("New line", state: &state) == "New line")
        expect(!state.endedWithBoundaryCommand)

        // An opening command is not a boundary for the next one.
        state.lastEmittedCharacter = "."
        expect(SpokenCommandFormatter.format("Open parenthesis.", state: &state) == "(")
        expect(!state.endedWithBoundaryCommand)

        let unchanged = state
        expect(SpokenCommandFormatter.format("", state: &state) == "")
        expect(state == unchanged)
    }

    private static func checkFormatterFallsBackToTypedText() {
        func format(_ text: String, after previous: Character) -> String {
            var state = SpokenCommandFormatter.SessionState()
            state.lastEmittedCharacter = previous
            return SpokenCommandFormatter.format(text, state: &state)
        }

        // The joiner owns the space before a bracket that starts a segment.
        expect(format("Open parenthesis, a", after: ".") == "(a")
        expect(format("Open parenthesis, a", after: "。") == "（a")
        expect(format("Close parenthesis", after: "。") == "）")
        expect(format("Question mark.", after: "。") == "？")

        expect(format("Question mark.", after: "？") == "")
        expect(format("Full stop.", after: ".") == "")
        expect(format("Ellipsis.", after: ".") == "...")

        // "…" is not a clause boundary, so a repeat only counts after a command.
        expect(format("Ellipsis.", after: "…") == "Ellipsis.")
        expect(joined([("等等，省略号。", chinese), ("Ellipsis.", english)]) == "等等……")

        expect(format("New line", after: "\n") == "\n")
        expect(format("New line", after: "👍") == "\n")
        expect(format("New line", after: "a") == "New line")
    }

    private static func checkBatchParity() {
        let vocabularies = [
            DomainVocabulary(),
            DomainVocabulary(terms: [.init(text: "SayType", replacements: ["say type"])]),
        ]
        for vocabulary in vocabularies {
            for input in batchInputs {
                let batch = BilingualTranscriptPostProcessor.process(input, vocabulary: vocabulary)
                for language in [english, chinese, nil] {
                    expect(joined([(input, language)], vocabulary: vocabulary) == batch)
                }
            }
        }
    }

    private static func deltas(
        _ segments: [Segment],
        vocabulary: DomainVocabulary = DomainVocabulary()
    ) -> [String] {
        var processor = IncrementalBilingualPostProcessor(vocabulary: vocabulary)
        return segments.map { processor.process($0.text, language: $0.language) }
    }

    private static func joined(
        _ segments: [Segment],
        vocabulary: DomainVocabulary = DomainVocabulary()
    ) -> String {
        deltas(segments, vocabulary: vocabulary).joined()
    }

    private static let parenthesisSegments: [Segment] = [
        ("See the notes.", english), ("Open parenthesis, draft only.", english), ("Close parenthesis.", english),
    ]

    /// Every `SpokenCommandFormatter` and `BilingualTranscriptPostProcessor` input in `main.swift`.
    private static let batchInputs = [
        "add a new line of code",
        "press the tab key",
        "came to a full stop",
        "a question mark over the launch",
        "这里需要换行",
        "这里需要换行。",
        "部分号码",
        "We should add a new line.",
        "New line of code.",
        "He said \"new line\"",
        "(new line)",
        "First. New line. Second.",
        "First, newline, second.",
        "First. Next line. Second.",
        "第一句。换行。第二句。",
        "First. New paragraph. Second.",
        "First. Next paragraph. Second.",
        "第一段。另起一段。第二段。",
        "第一段。新段落。第二段。",
        "Col A, tab key, Col B",
        "Are you ready, question mark.",
        "你好，问号。",
        "Watch out, exclamation mark.",
        "Watch out, exclamation point.",
        "太棒了，感叹号。",
        "First, semicolon, second.",
        "第一项，分号，第二项。",
        "Wait, ellipsis, let me check.",
        "等等，省略号，我看看。",
        "Done, full stop.",
        "你好，full stop。",
        "Items, open parenthesis, a and b, close parenthesis, are ready.",
        "测试，左括号，内容，右括号。",
        "左括号，测试，右括号。",
        "第一句。左括号，注释，右括号。",
        "预算，左括号，100，右括号。",
        "测试，左括号，API，右括号。",
        "Test, open parenthesis, 中文, close parenthesis.",
        "测试，左括号，内容，右括号，问号。",
        "测试，左括号，内容，右括号，question mark.",
        "Test, open parenthesis, a, open parenthesis, 中文, close parenthesis, close parenthesis.",
        "Index, open bracket, 0, close bracket.",
        "He said, open quote, hello, close quote.",
        "? Question mark.",
        "Are you ready? Question mark.",
        "Are you ready, question mark?",
        "Are you ready, question mark ?",
        "Are you ready, question mark . Next.",
        "Are you ready, question mark   \nNext.",
        "First. New line . Second.",
        "Line 1\r\nOpen parenthesis, a, close parenthesis.",
        "First. New line\r\nSecond.",
        "你好？问号。",
        "Wow! Exclamation mark.",
        "Wait... Ellipsis.",
        "Done. Full stop.",
        "First. Question mark. New line. Second.",
        "Hello, open parenthesis, world, close parenthesis. New line. Next.",
        "Sounds great! 👍 New line. Next.",
        "Flag 🇹🇼 New line. Heart ❤️ New line. Done.",
        "Sounds great! Thumbs up emoji. New line. I will send the updated slides before five.",
        "我用say type写代码，点赞表情。换行。继续。",
        "",
    ]
}
