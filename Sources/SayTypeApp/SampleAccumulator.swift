import Foundation

/// Lock-protected microphone buffer addressed by absolute sample position.
///
/// Batch recording never discards, so the cap limits the whole recording. Live typing discards
/// decoded audio, so the same cap limits only what has not been decoded yet.
final class SampleAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumSampleCount: Int
    private var samples: [Float]
    /// Index in `samples` of the oldest sample that was not discarded.
    private var head = 0
    /// Absolute position of `samples[0]`.
    private var storageStart: Int64 = 0
    private var loggedCapReached = false

    init(initialCapacity: Int, maximumSampleCount: Int) {
        self.maximumSampleCount = maximumSampleCount
        self.samples = []
        self.samples.reserveCapacity(min(initialCapacity, maximumSampleCount))
    }

    /// Live-typing buffer. `uncommittedSampleCap` limits samples that were not discarded yet.
    convenience init(uncommittedSampleCap: Int) {
        self.init(initialCapacity: 240_000, maximumSampleCount: uncommittedSampleCap)
    }

    /// Samples ever stored. Dropped samples get no position, so this is also the next position.
    var totalSamplesWritten: Int64 {
        lock.withLock { storageStart + Int64(samples.count) }
    }

    /// Equals `totalSamplesWritten` when nothing is stored.
    var oldestAvailableSample: Int64 {
        lock.withLock { storageStart + Int64(head) }
    }

    /// Floats held in memory, including discarded ones that were not compacted yet. Tests only.
    var storedSampleCount: Int {
        lock.withLock { samples.count }
    }

    func append(_ buffer: UnsafeBufferPointer<Float>) {
        _ = appendReportingRange(buffer)
    }

    /// Returns the positions that were stored. Shorter than `buffer` once the cap is reached.
    func appendReportingRange(_ buffer: UnsafeBufferPointer<Float>) -> Range<Int64> {
        var shouldLogCap = false
        lock.lock()
        let start = storageStart + Int64(samples.count)
        let accepted = min(buffer.count, max(0, maximumSampleCount - (samples.count - head)))
        if accepted == buffer.count {
            samples.append(contentsOf: buffer)
        } else {
            samples.append(contentsOf: buffer.prefix(accepted))
            shouldLogCap = !loggedCapReached
            loggedCapReached = true
        }
        lock.unlock()

        if shouldLogCap {
            AppLog.write("audio capture reached maximum safety cap samples=\(maximumSampleCount)")
        }
        return start..<(start + Int64(accepted))
    }

    /// Copies the part of the range that is still stored.
    func readRange(startSample: Int64, endSample: Int64) -> [Float] {
        lock.withLock {
            let lower = max(startSample, storageStart + Int64(head))
            let upper = min(endSample, storageStart + Int64(samples.count))
            guard lower < upper else { return [] }
            return Array(samples[Int(lower - storageStart)..<Int(upper - storageStart)])
        }
    }

    /// Frees everything before `sample`. Positions already discarded are ignored.
    func discard(upToSample sample: Int64) {
        lock.withLock {
            let target = min(max(sample - storageStart, Int64(head)), Int64(samples.count))
            head = Int(target)
            // Compact only when at least half is garbage, so each sample moves about once.
            if head >= 160_000, head >= samples.count / 2 {
                samples.removeFirst(head)
                storageStart += Int64(head)
                head = 0
            }
        }
    }

    /// Hands over the stored samples. Without earlier discards this never copies.
    func takeAllSamples() -> [Float] {
        lock.withLock {
            let result = head == 0 ? samples : Array(samples[head...])
            releaseStorage()
            return result
        }
    }

    func discard() {
        lock.withLock { releaseStorage() }
    }

    /// Call with the lock held.
    private func releaseStorage() {
        storageStart += Int64(samples.count)
        samples = []
        head = 0
    }
}
