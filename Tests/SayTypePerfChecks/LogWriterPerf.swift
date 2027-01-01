import Foundation
import SayTypeCore

enum LogWriterPerf {
    /// P6: what a caller pays for one log line while the writer rotates in the background.
    static func run() {
        let budget = 50.0
        let writes = 5_000
        let maxBytes: Int64 = 8 * 1024
        let message = String(repeating: "x", count: 80)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-log-perf-\(UUID().uuidString)", isDirectory: true)
        let writer = AsyncFileLogWriter(url: directory.appendingPathComponent("SayType.log"), maxBytes: maxBytes)

        let start = ContinuousClock.now
        for _ in 0..<writes {
            writer.write(message)
        }
        let elapsed = ContinuousClock.now - start
        writer.flush()

        // Both files within the cap means all but the last 16 KB of about 500 KB was rotated away.
        let sizes = [writer.url, writer.backupURL].map { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
        }
        try? FileManager.default.removeItem(at: directory)
        guard sizes.allSatisfy({ $0.map { $0 > 0 && $0 <= maxBytes } ?? false }) else {
            fail("P6 AsyncFileLogWriter.write: the log did not rotate")
        }

        let mean = elapsed / .microseconds(1) / Double(writes)
        print(String(format: "P6 AsyncFileLogWriter.write (rotating): %.2f µs mean (budget < %.0f µs)", mean, budget))
        guard mean < budget else {
            fail("P6 AsyncFileLogWriter.write is over budget")
        }
    }

    private static func fail(_ message: String) -> Never {
        fputs("\(message)\n", stderr)
        exit(1)
    }
}
