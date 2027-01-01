import CoreGraphics
import Foundation
import SayTypeCore

enum LiveTypingContractChecks {
    static func run() {
        checkDeliveryModeDefaults()
        checkDeliveryModeRoundTrip()
        checkRecordingStateContract()
        checkRecordingStateUpdates()
        checkAudioLevelMeterWindows()
        checkAudioLevelMeterNormalization()
        checkAudioLevelMeterIgnoresBufferSizes()
        checkAudioLevelMeterDecayAndInvalidSamples()
        checkCaptureFrameMeter()
        checkPillFrame()
        checkPillScreenIndex()
        checkPillWidth()
        checkPillBarHeights()
        checkPillStates()
        checkPauseReasonTexts()
        checkLowEnergyCut()
        checkNeedsSpace()
        checkJoinerPunctuation()
        checkJoinerStraightQuotes()
        checkJoinerScriptBoundaries()
        checkJoinerKeepsWhitespace()
    }

    // MARK: Delivery mode

    private static func checkDeliveryModeDefaults() {
        expect(DictationDeliveryMode.default == .continual)
        expect(DictationDeliveryModePreferences.modeKey == "saytype.deliveryMode")
        expect(DictationDeliveryModePreferences.modeKey != DictationModePreferences.modeKey)

        withDefaults { defaults in
            let key = DictationDeliveryModePreferences.modeKey
            expect(DictationDeliveryModePreferences.current(in: defaults) == .continual)
            // Reading must not store the default.
            expect(defaults.object(forKey: key) == nil)

            defaults.set("bogus", forKey: key)
            expect(DictationDeliveryModePreferences.current(in: defaults) == .continual)
            expect(defaults.string(forKey: key) == "bogus")

            defaults.set(7, forKey: key)
            expect(DictationDeliveryModePreferences.current(in: defaults) == .continual)
        }
    }

    private static func checkDeliveryModeRoundTrip() {
        expect(DictationDeliveryMode.allCases == [.continual, .pasteAtEnd])

        withDefaults { defaults in
            for (mode, stored) in [(DictationDeliveryMode.pasteAtEnd, "pasteAtEnd"), (.continual, "continual")] {
                DictationDeliveryModePreferences.set(mode, in: defaults)
                expect(defaults.string(forKey: "saytype.deliveryMode") == stored)
                expect(DictationDeliveryModePreferences.current(in: defaults) == mode)
            }
        }
    }

    // MARK: State

    private static func checkRecordingStateContract() {
        let active = SayTypeState.recording(partialText: "a")
        let paused = SayTypeState.recording(partialText: "a", isLiveTypingPaused: true)
        expect(active == .recording(partialText: "a", isLiveTypingPaused: false))
        expect(active != paused)

        for fromHotKey in [false, true] {
            expect(active.toggleAction(fromHotKey: fromHotKey) == .stop)
            expect(paused.toggleAction(fromHotKey: fromHotKey) == .stop)
            expect(SayTypeState.pasting(text: "a").toggleAction(fromHotKey: fromHotKey) == .ignore)
        }

        expect(active.isBusy)
        expect(paused.isBusy)
        expect(SayTypeState.recording(partialText: "").statusText == "Recording")
        expect(active.statusText == "Recording: a")
        expect(
            SayTypeState.recording(partialText: "", isLiveTypingPaused: true).statusText
                == "Recording (live typing paused)"
        )
        expect(paused.statusText == "Recording (live typing paused): a")
    }

    private static func checkRecordingStateUpdates() {
        let active = SayTypeState.recording(partialText: "a")
        let paused = SayTypeState.recording(partialText: "a", isLiveTypingPaused: true)

        expect(!active.isLiveTypingPaused)
        expect(paused.isLiveTypingPaused)
        expect(!SayTypeState.idle.isLiveTypingPaused)

        expect(active.updatingPartialText("b") == .recording(partialText: "b"))
        expect(paused.updatingPartialText("b") == .recording(partialText: "b", isLiveTypingPaused: true))
        expect(active.updatingLiveTypingPaused(true) == paused)
        expect(paused.updatingLiveTypingPaused(false) == active)

        expect(SayTypeState.idle.updatingPartialText("b") == .idle)
        expect(SayTypeState.idle.updatingLiveTypingPaused(true) == .idle)
        let transcribing = SayTypeState.transcribing(partialText: "a")
        expect(transcribing.updatingPartialText("b") == transcribing)
        expect(transcribing.updatingLiveTypingPaused(true) == transcribing)
    }

    // MARK: Audio level

    private static func checkAudioLevelMeterWindows() {
        var meter = AudioLevelMeter(sampleRate: 16_000)
        expect(meter.level == 0)
        expect(process(square(532, 0.1), with: &meter) == nil)
        let level = process([0.1], with: &meter)
        expect(isClose(level, 0.56875))
        expect(level == meter.level)
        expect(process([], with: &meter) == nil)
    }

    private static func checkAudioLevelMeterNormalization() {
        let cases: [(rms: Double, level: Float)] = [(0.1, 0.875), (0.01, 0.375), (0.001, 0), (0, 0), (1, 1)]
        for (rms, level) in cases {
            expect(isClose(AudioLevelMeter.normalizedLevel(rms: rms), level))
        }
    }

    private static func checkAudioLevelMeterIgnoresBufferSizes() {
        let second = square(16_000, 0.1)

        var chunked = AudioLevelMeter(sampleRate: 16_000)
        var updates = 0
        for start in stride(from: 0, to: second.count, by: 137) {
            let chunk = Array(second[start..<min(start + 137, second.count)])
            if process(chunk, with: &chunked) != nil { updates += 1 }
        }
        expect(updates == 30)

        var whole = AudioLevelMeter(sampleRate: 16_000)
        expect(process(second, with: &whole) == whole.level)
        expect(whole.level > 0)
        expect(whole.level == chunked.level)
    }

    private static func checkAudioLevelMeterDecayAndInvalidSamples() {
        var meter = AudioLevelMeter(sampleRate: 16_000)
        guard let peak = process(square(533, 0.1), with: &meter) else {
            expect(false)
            return
        }
        expect(isClose(process(square(533, 0), with: &meter), peak * 0.82))

        var invalid = AudioLevelMeter(sampleRate: 16_000)
        expect(process([Float](repeating: .nan, count: 533), with: &invalid) == 0)
    }

    private static func checkCaptureFrameMeter() {
        expect(CaptureFrameMeter.frameSamples == 480)

        let samples = square(1_000, 0.1)
        var meter = CaptureFrameMeter(startSample: 100)
        var frames: [CapturedAudioFrame] = []
        for range in [0..<300, 300..<600, 600..<1_000] {
            Array(samples[range]).withUnsafeBufferPointer { buffer in
                meter.process(buffer) { frames.append($0) }
            }
        }
        expect(frames.map(\.startSample) == [100, 580])
        expect(frames.map(\.endSample) == [580, 1_060])
        expect(frames.allSatisfy { isClose($0.rms, 0.1) })
    }

    // MARK: Pill

    private static func checkPillFrame() {
        expect(
            RecordingPillLayout.frame(width: 200, visibleFrame: CGRect(x: 1_440, y: 80, width: 1_000, height: 800))
                == CGRect(x: 1_840, y: 144, width: 200, height: 34)
        )
        // Too short for the margin, so the pill touches the top of the visible frame instead.
        expect(
            RecordingPillLayout.frame(width: 200, visibleFrame: CGRect(x: 0, y: 80, width: 1_000, height: 50))
                == CGRect(x: 400, y: 96, width: 200, height: 34)
        )
    }

    private static func checkPillScreenIndex() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1_000, height: 800),
            CGRect(x: 1_000, y: 0, width: 1_000, height: 800)
        ]
        expect(RecordingPillLayout.screenIndex(containing: CGPoint(x: 1_000, y: 800), frames: screens) == 1)
        expect(RecordingPillLayout.screenIndex(containing: CGPoint(x: 999, y: 800), frames: screens) == 0)
        expect(RecordingPillLayout.screenIndex(containing: CGPoint(x: 2_500, y: 400), frames: screens) == nil)
        expect(RecordingPillLayout.screenIndex(containing: .zero, frames: []) == nil)
    }

    private static func checkPillWidth() {
        let failed = RecordingPillState.failed(message: "x")
        for (state, limit) in [(RecordingPillState.preparing, 220), (.finishing, 220), (failed, 380)] as [(RecordingPillState, CGFloat)] {
            expect(RecordingPillLayout.width(contentWidth: 20, state: state) == 140)
            expect(RecordingPillLayout.width(contentWidth: 999, state: state) == limit)
        }
        expect(RecordingPillLayout.width(contentWidth: 999, state: .paused(reason: .windowSwitched)) == 380)
        expect(RecordingPillLayout.width(contentWidth: 150.2, state: .preparing) == 151)
    }

    private static func checkPillBarHeights() {
        for level in [0, Float.nan] {
            let bars = RecordingPillLayout.barHeights(level: level, phase: 0.4)
            expect(bars.count == RecordingPillLayout.barCount)
            expect(bars == [Float](repeating: 0.12, count: 7))
        }
        let loud = RecordingPillLayout.barHeights(level: 5, phase: 0.4)
        expect(loud.count == 7)
        expect(loud.allSatisfy { $0 > 0.12 && $0 <= 1 })
    }

    private static func checkPillStates() {
        let listening = RecordingPillState.listening(badge: "EN", level: 0.2)
        let failed = RecordingPillState.failed(message: "No microphone")

        expect(listening.hasSameLayout(as: .listening(badge: "EN", level: 0.9)))
        expect(!listening.hasSameLayout(as: .listening(badge: "中", level: 0.2)))
        expect(!listening.hasSameLayout(as: .preparing))

        expect(listening.updatingLevel(0.7) == .listening(badge: "EN", level: 0.7))
        expect(RecordingPillState.preparing.updatingLevel(0.7) == .preparing)
        expect(failed.updatingLevel(0.7) == failed)

        let cases: [(state: RecordingPillState, text: String, delay: Duration?)] = [
            (.hidden, "", nil),
            (.preparing, "Preparing…", nil),
            (listening, "EN", nil),
            (.paused(reason: .windowSwitched), "Paused (window switched)", nil),
            (.loadingModel, "Loading model…", nil),
            (.finishing, "Finishing…", nil),
            (.finished, "Done", .milliseconds(600)),
            (failed, "No microphone", .seconds(2))
        ]
        for (state, text, delay) in cases {
            expect(state.text == text)
            expect(state.dismissDelay == delay)
        }
    }

    private static func checkPauseReasonTexts() {
        let cases: [(reason: LiveTypingPauseReason, pill: String, notice: String, stopped: String)] = [
            (
                .windowSwitched,
                "Paused (window switched)",
                "Window switched — live typing paused",
                "Stopped — focus changed, remaining text not pasted"
            ),
            (
                .clipboardChanged,
                "Clipboard changed — live typing paused",
                "Clipboard changed — live typing paused",
                "Stopped — clipboard changed, remaining text not pasted"
            ),
            (
                .pasteFailed,
                "Couldn’t type — live typing paused",
                "Couldn’t type — live typing paused",
                "Stopped — remaining text could not be pasted"
            )
        ]
        for (reason, pill, notice, stopped) in cases {
            expect(reason.pillText == pill)
            expect(reason.statusNotice == notice)
            expect(reason.stoppedMessage == stopped)
            expect(RecordingPillState.paused(reason: reason).text == pill)
        }
    }

    // MARK: Low-energy cut

    private static func checkLowEnergyCut() {
        expect(LowEnergyCut.rms([]) == 0)
        expect(isClose(LowEnergyCut.rms(square(100, 0.1)[...]), 0.1))

        let level = square(100, 0.1)
        expect(LowEnergyCut.centerOffset(in: level[0..<9], windowSamples: 10) == nil)
        expect(LowEnergyCut.centerOffset(in: level[0..<10], windowSamples: 10) == nil)
        expect(LowEnergyCut.centerOffset(in: level[...], windowSamples: 0) == nil)

        expect(LowEnergyCut.centerOffset(in: level[...], windowSamples: 10) == 5)

        // The dip starts 40 samples into the slice, so its centre is at 45 and not at 65.
        var dipped = level
        for index in 60..<70 { dipped[index] = 0 }
        expect(LowEnergyCut.centerOffset(in: dipped[20..<90], windowSamples: 10) == 45)
    }

    // MARK: Chunk joining

    private static func checkNeedsSpace() {
        func needsSpace(
            _ previous: Unicode.Scalar?,
            _ previousLanguage: String?,
            _ next: Unicode.Scalar?,
            _ nextLanguage: String?
        ) -> Bool {
            BilingualChunkJoiner.needsSpace(
                after: previous,
                previousLanguage: previousLanguage,
                before: next,
                nextLanguage: nextLanguage
            )
        }

        expect(needsSpace(".", "English", "T", "English"))
        expect(!needsSpace("了", "Chinese", "T", "English"))
        expect(needsSpace("I", "Chinese", "i", "Chinese"))
        expect(needsSpace(nil, nil, nil, nil))
        expect(!needsSpace(nil, "Chinese", "i", "Chinese"))
        expect(!needsSpace("I", "Japanese", "3", "English"))
        expect(needsSpace("é", "Cantonese", "a", "English"))
    }

    private static func checkJoinerPunctuation() {
        expect(joined([("See the notes.", "English"), ("(", "English"), ("draft only.", "English"), (")", "English"), ("Next", "English")])
            == "See the notes. (draft only.) Next")
        expect(joined([("He said", "English"), ("“", "English"), ("hi", "English"), ("”", "English"), ("twice", "English")])
            == "He said “hi” twice")
        expect(joined([("Is it done", "English"), ("?", "English"), ("Yes", "English")]) == "Is it done? Yes")
        expect(joined([("你好。", "Chinese"), ("（", "Chinese"), ("备注。", "Chinese"), ("）", "English")]) == "你好。（备注。）")
        // A sentence end before a Latin letter needs a space, even between chunks tagged as Chinese.
        expect(joined([("用API.", "Chinese"), ("Next", "Chinese")]) == "用API. Next")
    }

    private static func checkJoinerStraightQuotes() {
        expect(joined([("He said.", "English"), ("\"", "English"), ("hi.", "English"), ("\"", "English"), ("Then left.", "English")])
            == "He said. \"hi.\" Then left.")
        // A new line closes a quote that was never finished, so the next quote opens again.
        expect(joined([("\"", "English"), ("one", "English"), ("\n", "English"), ("two", "English"), ("\"", "English"), ("three", "English")])
            == "\"one\ntwo \"three")
    }

    private static func checkJoinerScriptBoundaries() {
        expect(joined([("Hello.", "English"), ("你好。", "Chinese"), ("Bye.", "English")]) == "Hello.你好。Bye.")
        expect(joined([("我用API", "Chinese"), ("is fine", "Chinese")]) == "我用API is fine")
        expect(joined([("One.", "English"), ("Two.", "English")]) == "One. Two.")
        // The scalars decide even when the detected language is wrong or missing.
        expect(joined([("你好", "English"), ("world", "English")]) == "你好world")
        expect(joined([("one", nil), ("two", nil)]) == "one two")
    }

    private static func checkJoinerKeepsWhitespace() {
        var joiner = BilingualChunkJoiner()
        expect(joiner.lastEmittedScalar == nil)
        expect(joiner.join("", language: "English") == "")
        expect(joiner == BilingualChunkJoiner())

        expect(joiner.join("Hello there.", language: "English") == "Hello there.")
        expect(joiner.lastEmittedScalar == ".")
        expect(joiner.lastDetectedLanguage == "English")
        expect(joiner.join("\n\n", language: "English") == "\n\n")
        expect(joiner.join("Next", language: "English") == "Next")
        expect(joiner.join("\t", language: "English") == "\t")
        expect(joiner.join("  point \n", language: "English") == "  point \n")
        expect(joiner.lastEmittedScalar == "\n")

        // An empty chunk leaves the state alone.
        let before = joiner
        expect(joiner.join("", language: "Chinese") == "")
        expect(joiner == before)
    }

    // MARK: Helpers

    private static func joined(_ chunks: [(text: String, language: String?)]) -> String {
        var joiner = BilingualChunkJoiner()
        return chunks.map { joiner.join($0.text, language: $0.language) }.joined()
    }

    private static func square(_ count: Int, _ level: Float) -> [Float] {
        (0..<count).map { $0.isMultiple(of: 2) ? level : -level }
    }

    private static func process(_ samples: [Float], with meter: inout AudioLevelMeter) -> Float? {
        samples.withUnsafeBufferPointer { meter.process($0) }
    }

    private static func isClose(_ value: Float?, _ expected: Float) -> Bool {
        guard let value else { return false }
        return abs(value - expected) < 1e-5
    }

    /// The suite is a path in a temporary directory, so no file is left in the real preferences.
    private static func withDefaults(_ body: (UserDefaults) -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-live-typing-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            expect(false)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = root.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            expect(false)
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        body(defaults)
    }
}
