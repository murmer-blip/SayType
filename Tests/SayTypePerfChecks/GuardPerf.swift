import Foundation
import SayTypeCore

enum GuardPerf {
    private static let tokenCount = 512

    static func run() {
        let natural = naturalStepMicroseconds()
        let worst = worstCaseMicroseconds()
        report("P1 guard per step, \(tokenCount) natural tokens", mean: natural, budget: 2)
        report("P2 guard worst case, \(tokenCount) equal tokens", mean: worst, budget: 50)
    }

    /// Mean cost of one check per generated token while the output grows to 512 tokens.
    private static func naturalStepMicroseconds() -> Double {
        // A skewed vocabulary gives frequent words recurring at irregular distances, as in prose.
        var state: UInt64 = 0x5A17_7E57
        let tokens = (0..<tokenCount).map { _ -> Int in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Double(state >> 33) / Double(1 << 31)
            return Int(unit * unit * 300)
        }

        let rounds = 400
        var detections = 0
        var generated: [Int] = []
        generated.reserveCapacity(tokenCount)
        let elapsed = ContinuousClock().measure {
            for _ in 0..<rounds {
                generated.removeAll(keepingCapacity: true)
                for token in tokens {
                    generated.append(token)
                    if Qwen3DecodingGuard.detectRepetitionLoop(in: generated) != nil { detections += 1 }
                }
            }
        }
        require(detections == 0, "P1 input must not contain a loop")
        return microseconds(elapsed) / Double(rounds * tokenCount)
    }

    /// Every period matches in full and is then rejected as a single-token run.
    private static func worstCaseMicroseconds() -> Double {
        let iterations = 20_000
        var detections = 0
        var tokens = [Int](repeating: 0, count: tokenCount)
        let elapsed = ContinuousClock().measure {
            for iteration in 1...iterations {
                // The input must change on every call, or the optimizer hoists the check out of the
                // loop. Refilling is included in the measured time.
                for index in tokens.indices { tokens[index] = iteration }
                if Qwen3DecodingGuard.detectRepetitionLoop(in: tokens, singleTokenMinRepeats: .max) != nil {
                    detections += 1
                }
            }
        }
        require(detections == 0, "P2 must examine and reject every period")
        return microseconds(elapsed) / Double(iterations)
    }

    private static func microseconds(_ duration: Duration) -> Double {
        duration / .microseconds(1)
    }

    private static func report(_ name: String, mean: Double, budget: Double) {
        print("\(name): \(String(format: "%.3f", mean)) µs mean (budget < \(String(format: "%.0f", budget)) µs)")
        require(mean < budget, "\(name) exceeded its budget")
    }

    private static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("GuardPerf failed: \(message)\n", stderr)
            exit(1)
        }
    }
}
