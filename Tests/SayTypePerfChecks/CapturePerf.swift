import Foundation
import SayTypeCore
import os

enum CapturePerf {
    static func run() {
        checkOptionsRead()
        // 10 minutes at 16 kHz.
        let samples = (0..<9_600_000).map { Float($0 % 32_000) / 16_000 - 1 }
        checkSubmit(samples)
        checkWrite(samples)
    }

    /// P3: runs at the start of every dictation, even when capture is off.
    private static func checkOptionsRead() {
        withTemporaryRoot { root in
            // A suite named by path keeps its plist out of the user's Preferences folder.
            let suiteName = root.appendingPathComponent("defaults").path
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: DebugCaptureOptions.sessionsKey)

            let iterations = 20_000
            var enabled = 0
            let elapsed = ContinuousClock().measure {
                for _ in 0..<iterations {
                    let options = DebugCaptureOptions.current(in: defaults)
                    if options.sessions, !options.audio { enabled += 1 }
                }
            }
            let mean = elapsed / .microseconds(1) / Double(iterations)
            report("P3 DebugCaptureOptions.current", mean, "µs/call mean", budget: 50)
            require(enabled == iterations, "P3 read the wrong switches")
        }
    }

    /// P4: the only capture work on the dictation path.
    private static func checkSubmit(_ samples: [Float]) {
        withStore(pending: 10) { store, log in
            var slowest = Duration.zero
            for _ in 0..<10 {
                let capture = makeCapture(samples)
                let elapsed = ContinuousClock().measure { store.submit(capture) }
                slowest = max(slowest, elapsed)
            }
            store.flush()
            report("P4 DebugSessionStore.submit, 9.6M samples", slowest / .milliseconds(1), "ms max of 10", budget: 5)
            let messages = log.withLock { $0 }
            require(
                messages.count == 10 && messages.allSatisfy { $0.hasPrefix("debug capture saved ") },
                "P4 dropped or failed a capture"
            )
        }
    }

    /// P5: background cost of one 10-minute capture.
    private static func checkWrite(_ samples: [Float]) {
        withStore(pending: 1) { store, _ in
            let capture = makeCapture(samples)
            let elapsed = ContinuousClock().measure {
                store.submit(capture)
                store.flush()
            }
            report("P5 write 10-minute JSON and WAV", elapsed / .milliseconds(1), "ms", budget: 3_000)

            let stem = DebugSessionStore.fileStem(startedAt: capture.record.startedAt, id: capture.record.id)
            require(size(store.directory, "\(stem).wav") == 44 + 2 * samples.count, "P5 WAV is missing or truncated")
            require((size(store.directory, "\(stem).json") ?? 0) > 0, "P5 JSON is missing or empty")
        }
    }

    private static func makeCapture(_ samples: [Float]) -> DebugSessionCapture {
        DebugSessionCapture(
            options: DebugCaptureOptions(sessions: true, audio: true),
            record: DebugSessionRecord(
                startedAt: Date(), build: BuildMetadata(version: "1", build: "1", gitSHA: nil, gitDirty: nil),
                mode: .bilingual, outcome: .pasted
            ),
            samples: samples
        )
    }

    private static func withStore(
        pending: Int, _ body: (DebugSessionStore, OSAllocatedUnfairLock<[String]>) -> Void
    ) {
        withTemporaryRoot { root in
            let log = OSAllocatedUnfairLock(initialState: [String]())
            let store = DebugSessionStore(
                directory: root.appendingPathComponent("sessions", isDirectory: true),
                limits: .init(pending: pending), queueLabel: "com.saytype.perfchecks.debugcapture"
            ) { message in
                log.withLock { $0.append(message) }
            }
            body(store, log)
        }
    }

    private static func withTemporaryRoot(_ body: (URL) -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-capture-perf-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        failureCleanup = { try? FileManager.default.removeItem(at: root) }
        body(root)
        failureCleanup()
        failureCleanup = {}
    }

    /// `exit` skips `defer`, and these directories hold up to 200 MB.
    nonisolated(unsafe) private static var failureCleanup: () -> Void = {}

    private static func size(_ directory: URL, _ name: String) -> Int? {
        let path = directory.appendingPathComponent(name).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
    }

    private static func report(_ label: String, _ value: Double, _ unit: String, budget: Double) {
        print("\(label): \(String(format: "%.4f", value)) \(unit) (budget \(Int(budget)))")
        require(value < budget, "\(label) exceeded its budget")
    }

    private static func require(_ condition: Bool, _ message: String) {
        guard !condition else { return }
        fputs("Perf check failed: \(message)\n", stderr)
        failureCleanup()
        exit(1)
    }
}
