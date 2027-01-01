import SayTypeCore

enum SpeechSegmenterChecks {
    private static let frameSamples = 480

    static func run() {
        checkPauseSealsAfterSilenceCommit()
        checkSilenceIsNeverASegment()
        checkShortPhrasesMerge()
        checkShortPhraseSealsAtMaximumDuration()
        checkForcedCutLandsInTheQuietestWindow()
        checkSteadyNoiseYieldsOneFalseStart()
        checkSoftEndingIsKept()
        checkClickIsIgnored()
        checkFinishSealsRemainingSpeech()
        checkChunkingDoesNotChangeSegments()
        checkSegmentAndWatermarkInvariants()
        checkNothingHappensAfterFinish()
        checkSilenceAfterForcedCutIsDropped()
        checkNonFiniteSamplesInSilenceAreIgnored()
        checkNonFiniteSampleDoesNotMoveForcedCut()
        checkShortRemainderAfterForcedCutSealsOnPause()
        checkMinimumSpeechBoundary()
    }

    /// V1 and V2.
    private static func checkPauseSealsAfterSilenceCommit() {
        var segmenter = SpeechSegmenter()
        let waiting = segmenter.append(square(20, 0) + square(67, 0.1) + square(21, 0))
        expect(waiting == SpeechSegmenterUpdate(segments: [], discardUpToSample: 6_400))

        let sealed = segmenter.append(square(1, 0))
        expect(sealed.segments == [SpeechSegment(range: 6_400..<44_160, reason: .pause)])
        // 109 frames minus 200 ms of lead-in.
        expect(sealed.discardUpToSample == 49_120)
        expect(segmenter.discardWatermark == 49_120)
        expect(segmenter.finish(endSample: 52_320) == nil)
    }

    /// V3.
    private static func checkSilenceIsNeverASegment() {
        var segmenter = SpeechSegmenter()
        let update = segmenter.append(square(2_000, 0))
        expect(update == SpeechSegmenterUpdate(segments: [], discardUpToSample: 956_800))
        expect(segmenter.finish(endSample: 960_000) == nil)
    }

    /// V4.
    private static func checkShortPhrasesMerge() {
        var segmenter = SpeechSegmenter()
        let first = segmenter.append(square(20, 0) + square(20, 0.1) + square(22, 0))
        expect(first == SpeechSegmenterUpdate(segments: [], discardUpToSample: 6_400))

        let second = segmenter.append(square(20, 0.1) + square(22, 0))
        expect(second.segments == [SpeechSegment(range: 6_400..<41_760, reason: .pause)])
        expect(second.discardUpToSample == 46_720)
    }

    /// V5.
    private static func checkShortPhraseSealsAtMaximumDuration() {
        var segmenter = SpeechSegmenter()
        let waiting = segmenter.append(square(20, 0.1) + square(379, 0))
        expect(waiting == SpeechSegmenterUpdate(segments: [], discardUpToSample: 0))

        let sealed = segmenter.append(square(1, 0))
        expect(sealed.segments == [SpeechSegment(range: 0..<12_000, reason: .pause)])
        expect(sealed.discardUpToSample == 188_800)
    }

    /// V6.
    private static func checkForcedCutLandsInTheQuietestWindow() {
        let samples = speechWithDip()
        let limit = 400 * frameSamples
        var segmenter = SpeechSegmenter()
        let waiting = segmenter.append(Array(samples[..<(limit - 1)]))
        expect(waiting == SpeechSegmenterUpdate(segments: [], discardUpToSample: 0))

        let cut = segmenter.append([samples[limit - 1]])
        expect(cut.segments == [SpeechSegment(range: 0..<170_800, reason: .forcedCut)])
        expect(cut.discardUpToSample == 170_800)

        let paused = segmenter.append(Array(samples[limit...]))
        expect(paused.segments == [SpeechSegment(range: 170_800..<242_400, reason: .pause)])
        expect(paused.discardUpToSample == 247_360)
    }

    /// V7. The first segment is the known false start before the noise floor adapts.
    private static func checkSteadyNoiseYieldsOneFalseStart() {
        var segmenter = SpeechSegmenter()
        let update = segmenter.append(noisySpeech())
        expect(update.segments == [
            SpeechSegment(range: 0..<50_400, reason: .pause),
            SpeechSegment(range: 92_800..<130_560, reason: .pause),
        ])
        expect(update.discardUpToSample == 135_520)
        expect(segmenter.noiseFloor > 0.009 && segmenter.noiseFloor < 0.011)
    }

    /// V8.
    private static func checkSoftEndingIsKept() {
        var segmenter = SpeechSegmenter()
        let update = segmenter.append(square(20, 0.1) + square(40, 0.004) + square(22, 0))
        expect(update.segments == [SpeechSegment(range: 0..<31_200, reason: .pause)])
        expect(update.discardUpToSample == 36_160)
    }

    /// V9.
    private static func checkClickIsIgnored() {
        var segmenter = SpeechSegmenter()
        let update = segmenter.append(square(2, 0.1) + square(100, 0))
        expect(update == SpeechSegmenterUpdate(segments: [], discardUpToSample: 45_760))
        expect(segmenter.finish(endSample: 48_960) == nil)
    }

    /// V10 and V11.
    private static func checkFinishSealsRemainingSpeech() {
        var phrase = SpeechSegmenter()
        expect(phrase.append(square(20, 0.1)).segments.isEmpty)
        expect(phrase.finish(endSample: 9_600) == SpeechSegment(range: 0..<9_600, reason: .final))

        var unconfirmed = SpeechSegmenter()
        expect(unconfirmed.append(square(2, 0.1)).segments.isEmpty)
        expect(unconfirmed.finish(endSample: 960) == SpeechSegment(range: 0..<960, reason: .final))
    }

    /// V12.
    private static func checkChunkingDoesNotChangeSegments() {
        let expected = [
            SpeechSegment(range: 0..<170_800, reason: .forcedCut),
            SpeechSegment(range: 170_800..<242_400, reason: .pause),
        ]
        let samples = speechWithDip()
        var whole = SpeechSegmenter()
        let wholeUpdate = whole.append(samples)
        expect(wholeUpdate.segments == expected)

        var chunked = SpeechSegmenter()
        let updates = appendInChunks(of: 137, samples, to: &chunked)
        expect(updates.flatMap(\.segments) == expected)
        expect(updates.last?.discardUpToSample == wholeUpdate.discardUpToSample)
        expect(chunked.noiseFloor == whole.noiseFloor)
    }

    /// V13.
    private static func checkSegmentAndWatermarkInvariants() {
        for samples in [speechWithDip(), noisySpeech()] {
            // Stopping early leaves speech for `finish` to seal.
            for input in [samples, Array(samples.dropLast(30 * frameSamples))] {
                for size in [137, frameSamples, 4_096] {
                    checkInvariants(input, chunkSize: size)
                }
            }
        }
    }

    private static func checkInvariants(_ samples: [Float], chunkSize: Int) {
        var segmenter = SpeechSegmenter()
        var watermark = segmenter.discardWatermark
        var previousEnd: Int64 = 0
        var received: Int64 = 0

        func check(_ segment: SpeechSegment) {
            expect(!segment.range.isEmpty)
            expect(segment.range.lowerBound >= previousEnd)
            // The audio must not have been discarded by an earlier update.
            expect(segment.range.lowerBound >= watermark)
            expect(segment.range.upperBound <= received)
            previousEnd = segment.range.upperBound
        }

        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let chunk = Array(samples[start..<min(start + chunkSize, samples.count)])
            received += Int64(chunk.count)
            let update = segmenter.append(chunk)
            update.segments.forEach(check)
            expect(update.discardUpToSample >= watermark)
            expect(update.discardUpToSample <= received)
            expect(update.discardUpToSample == segmenter.discardWatermark)
            watermark = update.discardUpToSample
        }
        if let last = segmenter.finish(endSample: received) { check(last) }
        expect(segmenter.discardWatermark >= watermark)
        expect(previousEnd > 0)
    }

    /// V14.
    private static func checkNothingHappensAfterFinish() {
        var segmenter = SpeechSegmenter()
        expect(segmenter.append(square(20, 0.1)).segments.isEmpty)
        expect(segmenter.finish(endSample: 9_600) != nil)
        let watermark = segmenter.discardWatermark
        expect(segmenter.finish(endSample: 9_600) == nil)

        let late = segmenter.append(square(67, 0.1) + square(22, 0))
        expect(late == SpeechSegmenterUpdate(segments: [], discardUpToSample: watermark))
        expect(segmenter.finish(endSample: 52_320) == nil)
    }

    private static func checkSilenceAfterForcedCutIsDropped() {
        // The quietest window is the silence just before the 12 s limit.
        var segmenter = SpeechSegmenter()
        let cut = segmenter.append(square(390, 0.1) + square(10, 0))
        expect(cut.segments.map(\.reason) == [.forcedCut])
        expect(cut.segments.first?.range.lowerBound == 0)
        let cutSample = cut.segments[0].range.upperBound
        expect(cutSample > 187_200 && cutSample < 192_000)

        let silence = segmenter.append(square(100, 0))
        expect(silence == SpeechSegmenterUpdate(segments: [], discardUpToSample: 236_800))
        expect(segmenter.finish(endSample: 240_000) == nil)
    }

    private static func checkNonFiniteSamplesInSilenceAreIgnored() {
        let clean = square(20, 0) + square(67, 0.1) + square(22, 0) + square(67, 0.1) + square(22, 0)
        var reference = SpeechSegmenter()
        let expected = reference.append(clean)
        expect(expected.segments == [
            SpeechSegment(range: 6_400..<44_160, reason: .pause),
            SpeechSegment(range: 49_120..<86_880, reason: .pause),
        ])

        for value in [Float.nan, .infinity, -.infinity] {
            var samples = clean
            // Three frames of leading silence, enough to start speech, then one early in the pause.
            for frame in [5, 6, 7, 89] { samples[frame * frameSamples + 100] = value }
            var segmenter = SpeechSegmenter()
            expect(segmenter.append(samples) == expected)
            expect(segmenter.noiseFloor.isFinite)
            expect(segmenter.noiseFloor == reference.noiseFloor)
        }
    }

    private static func checkNonFiniteSampleDoesNotMoveForcedCut() {
        for value in [Float.nan, .infinity, -.infinity] {
            var samples = speechWithDip()
            // Inside the search window, ahead of the dip.
            samples[160_000] = value
            var segmenter = SpeechSegmenter()
            expect(segmenter.append(samples).segments == [
                SpeechSegment(range: 0..<170_800, reason: .forcedCut),
                SpeechSegment(range: 170_800..<242_400, reason: .pause),
            ])
            expect(segmenter.noiseFloor.isFinite)
        }
    }

    private static func checkShortRemainderAfterForcedCutSealsOnPause() {
        var speech = square(410, 0.1)
        for index in 188_000..<189_600 { speech[index] *= 0.1 }
        var segmenter = SpeechSegmenter()
        // About 0.5 s of speech follows the cut, less than the 1 s minimum.
        expect(segmenter.append(speech + square(22, 0)).segments == [
            SpeechSegment(range: 0..<188_800, reason: .forcedCut),
            SpeechSegment(range: 188_800..<199_200, reason: .pause),
        ])
    }

    /// 33 frames are 0.99 s and 34 are 1.02 s, either side of the 1 s minimum.
    private static func checkMinimumSpeechBoundary() {
        var below = SpeechSegmenter()
        expect(below.append(square(33, 0.1) + square(22, 0)).segments.isEmpty)

        var above = SpeechSegmenter()
        expect(above.append(square(34, 0.1) + square(22, 0)).segments == [
            SpeechSegment(range: 0..<18_720, reason: .pause),
        ])
    }

    private static func speechWithDip() -> [Float] {
        var speech = square(500, 0.1)
        for index in 170_000..<171_600 { speech[index] *= 0.1 }
        return speech + square(22, 0)
    }

    private static func noisySpeech() -> [Float] {
        square(200, 0.01) + square(67, 0.1) + square(22, 0.01)
    }

    private static func appendInChunks(
        of size: Int,
        _ samples: [Float],
        to segmenter: inout SpeechSegmenter
    ) -> [SpeechSegmenterUpdate] {
        var updates: [SpeechSegmenterUpdate] = []
        for start in stride(from: 0, to: samples.count, by: size) {
            updates.append(segmenter.append(Array(samples[start..<min(start + size, samples.count)])))
        }
        return updates
    }

    /// Alternates `+level` and `-level`, so the RMS of every frame is `level`.
    private static func square(frames: Int, level: Float) -> [Float] {
        (0..<(frames * frameSamples)).map { $0.isMultiple(of: 2) ? level : -level }
    }

    private static func square(_ frames: Int, _ level: Float) -> [Float] {
        square(frames: frames, level: level)
    }
}
