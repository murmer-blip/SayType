import Foundation

/// One 30 ms frame of 16 kHz audio that is already readable from the sample buffer.
public struct CapturedAudioFrame: Equatable, Sendable {
    public let rms: Float
    /// Absolute positions since recording began.
    public let startSample: Int64
    public let endSample: Int64

    public init(rms: Float, startSample: Int64, endSample: Int64) {
        self.rms = rms
        self.startSample = startSample
        self.endSample = endSample
    }
}

/// Cuts consecutive samples into 480-sample frames. Confined to the tap's serial callback.
public struct CaptureFrameMeter: Sendable {
    public static let frameSamples = 480

    private var frameStart: Int64
    private var sumOfSquares = 0.0
    private var count = 0

    /// `startSample` is the position of the next sample that will be passed to `process`.
    public init(startSample: Int64 = 0) {
        frameStart = startSample
    }

    public mutating func process(_ samples: UnsafeBufferPointer<Float>, onFrame: (CapturedAudioFrame) -> Void) {
        for sample in samples {
            let value = Double(sample)
            if value.isFinite { sumOfSquares += value * value }
            count += 1
            guard count == Self.frameSamples else { continue }
            let end = frameStart + Int64(count)
            let rms = Float((sumOfSquares / Double(count)).squareRoot())
            onFrame(CapturedAudioFrame(rms: rms, startSample: frameStart, endSample: end))
            frameStart = end
            sumOfSquares = 0
            count = 0
        }
    }
}
