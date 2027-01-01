import Foundation
import SayTypeCore

/// One decode, in the terms the pipeline needs. Keeps this file free of MLX, so
/// `SayTypeCaptureChecks` can run it with a fake decoder.
struct DecodedSegment: Sendable {
    var text: String
    var detectedLanguage: String?
    var stats: Qwen3DecodingStats
    var processingSeconds: Double
}

/// Live typing for Bilingual mode: audio buffer, pauses, decoding queue and post-processing.
/// Create one per recording.
@MainActor
final class BilingualSegmentPipeline {
    typealias Decode = @Sendable ([Float]) async throws -> DecodedSegment

    /// Undecoded audio the buffer may hold: 60 s at 16 kHz.
    static let uncommittedSampleCap = 960_000
    /// Longest audio given to one decode: 30 s at 16 kHz.
    static let maximumDecodeSamples: Int64 = 480_000

    private(set) var isSealed = false
    private(set) var sealedSegments = 0
    private(set) var decodes = 0
    private(set) var stats = Qwen3DecodingStats()
    private(set) var processingSeconds = 0.0
    private(set) var detectedLanguage: String?

    private let accumulator: SampleAccumulator
    private let decode: Decode
    private let onCommit: (String) -> Void
    private let onError: (Error) -> Void
    private let trace: DictationSessionTrace?

    private var segmenter = SpeechSegmenter()
    private var postProcessor: IncrementalBilingualPostProcessor
    /// Next sample to give to the segmenter.
    private var cursor: Int64 = 0
    private var segmenterWatermark: Int64 = 0
    /// Sealed but not decoded. Only positions are queued; the audio stays in `accumulator`, so its
    /// cap really limits everything undecoded.
    private var pending: [SpeechSegment] = []
    private var worker: Task<Void, Never>?
    private var failure: (any Error)?
    private var isCancelled = false
    private var tail = ""

    init(
        accumulator: SampleAccumulator,
        vocabulary: DomainVocabulary,
        trace: DictationSessionTrace?,
        decode: @escaping Decode,
        onCommit: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.accumulator = accumulator
        self.decode = decode
        self.trace = trace
        self.onCommit = onCommit
        self.onError = onError
        postProcessor = IncrementalBilingualPostProcessor(vocabulary: vocabulary)
    }

    /// True while audio is waiting for, or going through, the decoder.
    var hasWork: Bool { worker != nil || !pending.isEmpty }

    /// Gives all new audio to the segmenter. Safe to call at any rate.
    func ingest() {
        guard !isSealed, !isCancelled else { return }
        readNewAudio()
        startWorkerIfNeeded()
    }

    /// Call after the recorder stopped. Everything decoded from now on is returned by `drain`.
    func sealInput() {
        guard !isSealed, !isCancelled else { return }
        readNewAudio()
        if let last = segmenter.finish(endSample: cursor) { enqueue([last]) }
        // Only now: the open phrase must not be discarded before the segmenter returned it.
        isSealed = true
        startWorkerIfNeeded()
    }

    /// Waits for the queue, then returns the text that was never committed.
    func drain() async throws -> String {
        while let worker { await worker.value }
        accumulator.discard()
        if let failure { throw failure }
        return tail
    }

    /// Ends the session with the first error. While recording it is reported at once; after
    /// `sealInput`, `drain` throws it instead.
    func fail(_ error: Error) {
        guard failure == nil, !isCancelled else { return }
        failure = error
        if !isSealed { onError(error) }
    }

    /// Nothing is committed after this. A decode already on the GPU finishes and is ignored.
    func cancel() {
        isCancelled = true
        pending = []
        worker?.cancel()
        accumulator.discard()
    }

    private func readNewAudio() {
        let end = accumulator.totalSamplesWritten
        guard end > cursor else { return }
        let update = segmenter.append(accumulator.readRange(startSample: cursor, endSample: end))
        cursor = end
        segmenterWatermark = update.discardUpToSample
        enqueue(update.segments)
        discardUsedAudio()
    }

    private func enqueue(_ segments: [SpeechSegment]) {
        sealedSegments += segments.count
        pending.append(contentsOf: segments)
    }

    private func discardUsedAudio() {
        // After the last sample was read, nothing but `pending` is needed.
        let unread = isSealed ? cursor : segmenterWatermark
        accumulator.discard(upToSample: min(unread, pending.first?.range.lowerBound ?? .max))
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, failure == nil, !isCancelled, !pending.isEmpty else { return }
        worker = Task { @MainActor in await decodePending() }
    }

    private func decodePending() async {
        defer { worker = nil }
        while failure == nil, !isCancelled, !pending.isEmpty {
            let audio = takeNextAudio()
            do {
                let decoded = try await decode(audio)
                guard !isCancelled else { return }
                accept(decoded)
            } catch {
                fail(error)
            }
        }
    }

    /// Joins every segment that queued up during the last decode, up to 30 s. Silence between
    /// them is left out; each segment already carries its own padding.
    private func takeNextAudio() -> [Float] {
        var count = 0
        var total: Int64 = 0
        for segment in pending {
            let length = Int64(segment.range.count)
            guard count == 0 || total + length <= Self.maximumDecodeSamples else { break }
            total += length
            count += 1
        }
        var audio: [Float] = []
        audio.reserveCapacity(Int(total))
        for segment in pending.prefix(count) {
            audio += accumulator.readRange(startSample: segment.range.lowerBound, endSample: segment.range.upperBound)
        }
        pending.removeFirst(count)
        discardUsedAudio()
        return audio
    }

    private func accept(_ decoded: DecodedSegment) {
        decodes += 1
        stats.append(contentsOf: decoded.stats)
        processingSeconds += decoded.processingSeconds
        detectedLanguage = detectedLanguage ?? decoded.detectedLanguage
        trace?.decoding = DebugSessionRecord.Decoding(
            stats: stats, detectedLanguage: detectedLanguage, processingSeconds: processingSeconds
        )
        if !decoded.text.isEmpty { trace?.appendRaw(decoded.text, separator: "\n") }

        let delta = postProcessor.process(decoded.text, language: decoded.detectedLanguage)
        guard !delta.isEmpty else { return }
        trace?.appendProcessed(delta)
        if isSealed { tail += delta } else { onCommit(delta) }
    }
}
