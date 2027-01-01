import Foundation

public struct SpeechSegmenterConfiguration: Equatable, Sendable {
    public var sampleRate = 16_000
    public var frameSamples = 480
    public var leadInPaddingMs = 200
    public var tailPaddingMs = 150
    public var minSpeechDurationMs = 1_000
    public var silenceCommitMs = 650
    public var maxSegmentDurationMs = 12_000
    public var forcedCutSearchWindowMs = 2_500
    public var forcedCutEnergyWindowMs = 100

    /// Matches `Qwen3ASRMelSpectrogram.minimumRMS`.
    public var minimumNoiseFloor: Float = 0.002
    /// Keeps loud, steady speech from being learned as noise.
    public var maximumNoiseFloor: Float = 0.02
    public var minimumSpeechRMS: Float = 0.005
    public var onsetRatio: Float = 2.5
    public var offsetRatio: Float = 1.75
    /// 90 ms of sound to start speech, 150 ms of quiet to leave it.
    public var onsetFrames = 3
    public var offsetFrames = 5
    public var noiseRiseRate: Float = 0.02
    public var noiseFallRate: Float = 0.2
    public var noiseMinimumWindowFrames = 100

    public init() {}

    func samples(ms: Int) -> Int64 { Int64(ms) * Int64(sampleRate) / 1_000 }
}

public struct SpeechSegment: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case pause
        case forcedCut
        case final
    }

    /// Absolute sample positions since recording began.
    public let range: Range<Int64>
    public let reason: Reason

    public init(range: Range<Int64>, reason: Reason) {
        self.range = range
        self.reason = reason
    }
}

public struct SpeechSegmenterUpdate: Equatable, Sendable {
    /// Read the audio for these before discarding anything.
    public let segments: [SpeechSegment]
    /// The segmenter will never refer to samples before this position again.
    public let discardUpToSample: Int64

    public init(segments: [SpeechSegment], discardUpToSample: Int64) {
        self.segments = segments
        self.discardUpToSample = discardUpToSample
    }
}

/// Splits 16 kHz mono audio into phrases at pauses.
public struct SpeechSegmenter: Sendable {
    private struct OpenSegment: Sendable {
        var start: Int64
        var speechFrames: Int
        var lastSpeechEnd: Int64
        /// Starts at a forced cut, so it may be sealed however short it is.
        var isContinuation: Bool
    }

    private let configuration: SpeechSegmenterConfiguration
    private let frameLength: Int64
    private let leadIn: Int64
    private let tailPadding: Int64
    private let minSpeech: Int64
    private let silenceCommit: Int64
    private let maxSegment: Int64
    private let searchWindow: Int64
    private let energyWindow: Int

    private var carry: [Float] = []
    private var history: [Float] = []
    private var historyStart: Int64 = 0
    private var processedEnd: Int64 = 0
    private var committedEnd: Int64 = 0

    private var open: OpenSegment?
    private var recentSpeechFrameStarts: [Int64] = []
    private var isInSpeech = false
    private var onsetRun = 0
    private var onsetRunStart: Int64 = 0
    private var quietRun = 0
    private var windowMinimum = Float.greatestFiniteMagnitude
    private var windowFrames = 0
    private var isFinished = false

    public private(set) var noiseFloor: Float

    public init(configuration: SpeechSegmenterConfiguration = SpeechSegmenterConfiguration()) {
        self.configuration = configuration
        frameLength = Int64(configuration.frameSamples)
        leadIn = configuration.samples(ms: configuration.leadInPaddingMs)
        tailPadding = configuration.samples(ms: configuration.tailPaddingMs)
        minSpeech = configuration.samples(ms: configuration.minSpeechDurationMs)
        silenceCommit = configuration.samples(ms: configuration.silenceCommitMs)
        maxSegment = configuration.samples(ms: configuration.maxSegmentDurationMs)
        searchWindow = configuration.samples(ms: configuration.forcedCutSearchWindowMs)
        energyWindow = Int(configuration.samples(ms: configuration.forcedCutEnergyWindowMs))
        noiseFloor = configuration.minimumNoiseFloor
    }

    public var discardWatermark: Int64 {
        if let open { return open.start }
        let nextPossibleOnset = onsetRun > 0 ? onsetRunStart : processedEnd
        return max(committedEnd, nextPossibleOnset - leadIn)
    }

    /// Accepts any number of consecutive samples. Results do not depend on how they are split.
    public mutating func append(_ samples: [Float]) -> SpeechSegmenterUpdate {
        var sealed: [SpeechSegment] = []
        guard !isFinished else {
            return SpeechSegmenterUpdate(segments: sealed, discardUpToSample: discardWatermark)
        }
        // A single NaN or infinity would otherwise spread through the noise floor and cut search.
        carry.append(contentsOf: samples.lazy.map { $0.isFinite ? $0 : 0 })
        let buffered = carry
        let size = configuration.frameSamples
        var offset = 0
        while buffered.count - offset >= size {
            processFrame(buffered[offset..<(offset + size)], sealed: &sealed)
            offset += size
        }
        carry = Array(buffered[offset...])
        return SpeechSegmenterUpdate(segments: sealed, discardUpToSample: discardWatermark)
    }

    /// Seals whatever speech remains. `endSample` is the total number of samples recorded.
    public mutating func finish(endSample: Int64) -> SpeechSegment? {
        guard !isFinished else { return nil }
        isFinished = true
        if open == nil, onsetRun > 0 { confirmOnset(frameEnd: processedEnd) }
        guard let segment = open, segment.speechFrames > 0 else {
            open = nil
            return nil
        }
        open = nil
        // More generous than tailPadding, so a soft last syllable is not clipped.
        let end = min(endSample, segment.lastSpeechEnd + silenceCommit)
        guard end > segment.start else { return nil }
        committedEnd = end
        return SpeechSegment(range: segment.start..<end, reason: .final)
    }

    private mutating func processFrame(_ frame: ArraySlice<Float>, sealed: inout [SpeechSegment]) {
        let frameStart = processedEnd
        let frameEnd = frameStart + frameLength
        processedEnd = frameEnd
        remember(frame, frameEnd: frameEnd)

        let rms = LowEnergyCut.rms(frame)
        classify(rms: rms.isFinite ? rms : 0, frameStart: frameStart, frameEnd: frameEnd)

        guard let segment = open else { return }
        let silence = frameEnd - segment.lastSpeechEnd
        if silence >= silenceCommit {
            if segment.speechFrames == 0 {
                open = nil
                return
            }
            let hasEnoughSpeech = Int64(segment.speechFrames) * frameLength >= minSpeech
            let isAtLimit = frameEnd - segment.start >= maxSegment
            if hasEnoughSpeech || segment.isContinuation || isAtLimit {
                let end = min(frameEnd, segment.lastSpeechEnd + tailPadding)
                sealed.append(SpeechSegment(range: segment.start..<end, reason: .pause))
                committedEnd = end
                open = nil
            }
        } else if frameEnd - segment.start >= maxSegment {
            sealed.append(forceCut(segment, frameEnd: frameEnd))
        }
    }

    private mutating func classify(rms: Float, frameStart: Int64, frameEnd: Int64) {
        let onset = max(configuration.minimumSpeechRMS, noiseFloor * configuration.onsetRatio)
        let offset = noiseFloor * configuration.offsetRatio

        if isInSpeech {
            if rms >= offset {
                quietRun = 0
                recentSpeechFrameStarts.append(frameStart)
                open?.speechFrames += 1
                open?.lastSpeechEnd = frameEnd
            } else {
                quietRun += 1
                if quietRun >= configuration.offsetFrames {
                    isInSpeech = false
                    quietRun = 0
                }
            }
        } else if rms >= onset {
            if onsetRun == 0 { onsetRunStart = frameStart }
            onsetRun += 1
            if onsetRun >= configuration.onsetFrames { confirmOnset(frameEnd: frameEnd) }
        } else {
            onsetRun = 0
        }

        updateNoiseFloor(rms: rms, isSpeech: isInSpeech || onsetRun > 0)
    }

    private mutating func confirmOnset(frameEnd: Int64) {
        var segment = open ?? OpenSegment(
            start: max(committedEnd, onsetRunStart - leadIn),
            speechFrames: 0,
            lastSpeechEnd: onsetRunStart,
            isContinuation: false
        )
        for index in 0..<onsetRun {
            recentSpeechFrameStarts.append(onsetRunStart + Int64(index) * frameLength)
        }
        segment.speechFrames += onsetRun
        segment.lastSpeechEnd = frameEnd
        open = segment
        isInSpeech = true
        quietRun = 0
        onsetRun = 0
    }

    private mutating func updateNoiseFloor(rms: Float, isSpeech: Bool) {
        guard rms.isFinite else { return }
        if rms < noiseFloor {
            noiseFloor += (rms - noiseFloor) * configuration.noiseFallRate
        } else if !isSpeech {
            noiseFloor += (rms - noiseFloor) * configuration.noiseRiseRate
        }

        // Speech dips towards the background level within 3 s. Steady noise never does,
        // so the quietest recent frame exposes noise that was mistaken for speech.
        windowMinimum = min(windowMinimum, rms)
        windowFrames += 1
        if windowFrames >= configuration.noiseMinimumWindowFrames {
            noiseFloor = max(noiseFloor, windowMinimum)
            windowMinimum = .greatestFiniteMagnitude
            windowFrames = 0
        }
        noiseFloor = min(max(noiseFloor, configuration.minimumNoiseFloor), configuration.maximumNoiseFloor)
    }

    private mutating func forceCut(_ segment: OpenSegment, frameEnd: Int64) -> SpeechSegment {
        let lower = max(segment.start + minSpeech, frameEnd - searchWindow, historyStart)
        let window = history[Int(lower - historyStart)..<Int(frameEnd - historyStart)]
        let offset = LowEnergyCut.centerOffset(in: window, windowSamples: energyWindow) ?? window.count
        let cut = lower + Int64(offset)
        committedEnd = cut
        recentSpeechFrameStarts.removeAll { $0 < cut }
        open = OpenSegment(
            start: cut,
            speechFrames: recentSpeechFrameStarts.count,
            lastSpeechEnd: max(segment.lastSpeechEnd, cut),
            isContinuation: true
        )
        return SpeechSegment(range: segment.start..<cut, reason: .forcedCut)
    }

    private mutating func remember(_ frame: ArraySlice<Float>, frameEnd: Int64) {
        history.append(contentsOf: frame)
        let limit = Int(searchWindow)
        // Trim in batches so the array is not shifted on every frame.
        if history.count >= 2 * limit {
            let excess = history.count - limit
            history.removeFirst(excess)
            historyStart += Int64(excess)
            recentSpeechFrameStarts.removeAll { $0 < frameEnd - searchWindow }
        }
    }
}
