import Foundation
import SayTypeCore

enum LogWriterPerf {
    /// P6: what a caller pays for one log line while the writer rotates in the background.
    static func run() {
        let budget = 50.0
        let maxCallerShare = 0.4
        let burstWrites = 500
        let pacedBursts = 8
        let finalWrites = 1_000
        let maxBytes: Int64 = 8 * 1024
        let message = String(repeating: "x", count: 80)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-log-perf-\(UUID().uuidString)", isDirectory: true)
        let writer = AsyncFileLogWriter(url: directory.appendingPathComponent("SayType.log"), maxBytes: maxBytes)

        func timeWrites(_ count: Int) -> Duration {
            let start = ContinuousClock.now
            for _ in 0..<count {
                writer.write(message)
            }
            return ContinuousClock.now - start
        }

        // A burst is about six rotations of work. Waiting for only the first of them leaves a backlog,
        // so the next burst is timed while the writer is busy appending and rotating.
        var callerTime = Duration.zero
        var rotationsSeen = 0
        for _ in 0..<pacedBursts {
            let before = inode(of: writer.backupURL)
            callerTime += timeWrites(burstWrites)
            let deadline = ContinuousClock.now + .seconds(5)
            while inode(of: writer.backupURL) == before, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.0001)
            }
            // Every rotation moves the live file's inode to the backup path.
            if inode(of: writer.backupURL) != before { rotationsSeen += 1 }
        }
        // Checked before any flush(), which would otherwise do the rotating itself.
        guard rotationsSeen == pacedBursts else {
            try? FileManager.default.removeItem(at: directory)
            fail("P6 AsyncFileLogWriter.write: rotation followed only \(rotationsSeen) of \(pacedBursts) bursts")
        }

        // With nothing queued beforehand, synchronous I/O would put nearly all of this time in write().
        writer.flush()
        let finalStart = ContinuousClock.now
        let finalCallerTime = timeWrites(finalWrites)
        writer.flush()
        let callerShare = finalCallerTime / (ContinuousClock.now - finalStart)
        callerTime += finalCallerTime

        // Both files within the cap means all but the last 16 KB of about 500 KB was rotated away.
        let sizes = [writer.url, writer.backupURL].map { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
        }
        try? FileManager.default.removeItem(at: directory)
        guard sizes.allSatisfy({ $0.map { $0 > 0 && $0 <= maxBytes } ?? false }) else {
            fail("P6 AsyncFileLogWriter.write: the log did not rotate")
        }

        let mean = callerTime / .microseconds(1) / Double(pacedBursts * burstWrites + finalWrites)
        print(String(
            format: "P6 AsyncFileLogWriter.write (rotating): %.2f µs mean (budget < %.0f µs), "
                + "%d+ rotations before flush, caller/drain ratio %.3f (limit < %.1f)",
            mean, budget, rotationsSeen, callerShare, maxCallerShare
        ))
        guard mean < budget else {
            fail("P6 AsyncFileLogWriter.write is over budget")
        }
        guard callerShare < maxCallerShare else {
            fail("P6 AsyncFileLogWriter.write does its file I/O on the caller's thread")
        }
    }

    private static func inode(of url: URL) -> ino_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_ino : nil
    }

    private static func fail(_ message: String) -> Never {
        fputs("\(message)\n", stderr)
        exit(1)
    }
}
