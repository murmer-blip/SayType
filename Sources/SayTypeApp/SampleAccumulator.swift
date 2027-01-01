import Foundation

final class SampleAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumSampleCount: Int
    private var samples: [Float]
    private var loggedCapReached = false

    init(initialCapacity: Int, maximumSampleCount: Int) {
        self.maximumSampleCount = maximumSampleCount
        self.samples = []
        self.samples.reserveCapacity(min(initialCapacity, maximumSampleCount))
    }

    func append(_ buffer: UnsafeBufferPointer<Float>) {
        guard !buffer.isEmpty else { return }

        var shouldLogCap = false
        lock.lock()
        let remaining = maximumSampleCount - samples.count
        if remaining > 0 {
            if buffer.count <= remaining {
                samples.append(contentsOf: buffer)
            } else {
                samples.append(contentsOf: buffer.prefix(remaining))
                if !loggedCapReached {
                    loggedCapReached = true
                    shouldLogCap = true
                }
            }
        } else if !loggedCapReached {
            loggedCapReached = true
            shouldLogCap = true
        }
        lock.unlock()

        if shouldLogCap {
            AppLog.write("audio capture reached maximum safety cap samples=\(maximumSampleCount)")
        }
    }

    func takeAllSamples() -> [Float] {
        lock.lock()
        let result = samples
        samples = []
        lock.unlock()
        return result
    }

    func discard() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}
