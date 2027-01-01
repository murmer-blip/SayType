import Foundation

/// Turns microphone samples into a smoothed 0...1 level for the recording pill.
///
/// A value type with no lock, allocation or clock. Keep one per tap and call it only from that
/// tap's serial callback. Smoothing and throttling count samples, so results do not depend on
/// how the audio is split into buffers.
public struct AudioLevelMeter: Sendable {
    public struct Configuration: Equatable, Sendable {
        /// RMS at or below this level reads as 0.
        public var floorDecibels: Float = -55
        /// RMS at or above this level reads as 1.
        public var ceilingDecibels: Float = -15
        /// Share of the distance covered per window when the level rises.
        public var attack: Float = 0.65
        /// Share of the distance covered per window when the level falls.
        public var decay: Float = 0.18
        public var updatesPerSecond: Double = 30

        public init() {}
    }

    public private(set) var level: Float = 0

    private let configuration: Configuration
    private let windowSamples: Int
    private var sumOfSquares = 0.0
    private var windowCount = 0

    public init(sampleRate: Double, configuration: Configuration = Configuration()) {
        self.configuration = configuration
        windowSamples = max(1, Int((sampleRate / configuration.updatesPerSecond).rounded()))
    }

    /// Returns the newest level if at least one window completed, so a caller never publishes
    /// more than `updatesPerSecond` times a second. Non-finite samples count as silence.
    public mutating func process(frameCount: Int, sample: (Int) -> Float) -> Float? {
        var completedWindow = false
        for index in 0..<max(0, frameCount) {
            let value = Double(sample(index))
            if value.isFinite { sumOfSquares += value * value }
            windowCount += 1
            if windowCount == windowSamples {
                completeWindow()
                completedWindow = true
            }
        }
        return completedWindow ? level : nil
    }

    public mutating func process(_ samples: UnsafeBufferPointer<Float>) -> Float? {
        process(frameCount: samples.count) { samples[$0] }
    }

    public static func normalizedLevel(rms: Double, configuration: Configuration = Configuration()) -> Float {
        guard rms > 0 else { return 0 }
        let decibels = Float(20 * log10(rms))
        let range = configuration.ceilingDecibels - configuration.floorDecibels
        return min(max((decibels - configuration.floorDecibels) / range, 0), 1)
    }

    private mutating func completeWindow() {
        let rms = (sumOfSquares / Double(windowCount)).squareRoot()
        let target = Self.normalizedLevel(rms: rms, configuration: configuration)
        level += (target - level) * (target > level ? configuration.attack : configuration.decay)
        sumOfSquares = 0
        windowCount = 0
    }
}
