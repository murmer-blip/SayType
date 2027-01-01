import Foundation
import SayTypeCore

enum LogWriterChecks {
    static func run() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("saytype-log-\(UUID().uuidString)", isDirectory: true)
        let logURL = tempDir.appendingPathComponent("SayType.log", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = AsyncFileLogWriter(url: logURL, queueLabel: "com.saytype.checks.applog")

        // Measure non-blocking caller-thread dispatch time for 14 consecutive writes.
        let dispatchStart = ContinuousClock.now
        for i in 1...14 {
            writer.write("entry-\(i)")
        }
        let dispatchElapsed = ContinuousClock.now - dispatchStart
        expect(dispatchElapsed < .milliseconds(50))

        writer.flush()
        let content = try! String(contentsOf: logURL, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        expect(lines.count == 14)

        let isoFormatter = ISO8601DateFormatter()
        for (idx, line) in lines.enumerated() {
            let parts = line.split(separator: " ", maxSplits: 1)
            expect(parts.count == 2)
            expect(isoFormatter.date(from: String(parts[0])) != nil)
            expect(parts[1] == "entry-\(idx + 1)")
        }

        // Recovery after external deletion of the log file.
        try! FileManager.default.removeItem(at: logURL)
        writer.write("after-delete")
        writer.flush()
        let recreated = try! String(contentsOf: logURL, encoding: .utf8)
        expect(recreated.contains("after-delete"))

        // Concurrent callers preserve delivery of all lines after flush().
        let group = DispatchGroup()
        let concurrentQueue = DispatchQueue(label: "com.saytype.checks.concurrent", attributes: .concurrent)
        for i in 0..<20 {
            group.enter()
            concurrentQueue.async {
                writer.write("concurrent-\(i)")
                group.leave()
            }
        }
        group.wait()
        writer.flush()
        let finalContent = try! String(contentsOf: logURL, encoding: .utf8)
        let finalLines = finalContent.split(separator: "\n", omittingEmptySubsequences: true)
        expect(finalLines.count == 21)

        // Keep the descriptor open across a rename followed by immediate replacement.
        writer.write("before-rotation")
        let deadline = ContinuousClock.now + .seconds(2)
        while (try? String(contentsOf: logURL, encoding: .utf8).contains("before-rotation")) != true {
            expect(ContinuousClock.now < deadline)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let rotatedURL = tempDir.appendingPathComponent("SayType.log.1")
        try! FileManager.default.moveItem(at: logURL, to: rotatedURL)
        try! Data().write(to: logURL)
        writer.write("after-rotation")
        writer.flush()
        expect(try! String(contentsOf: logURL, encoding: .utf8).contains("after-rotation"))
        expect(try! !String(contentsOf: rotatedURL, encoding: .utf8).contains("after-rotation"))

        checkRotationKeepsOneBackupWithoutGaps()
        checkRotationCanBeTurnedOff()
        checkPermissionsAreTightened()
        checkOversizedLineIsWrittenWhole()
        checkBlockedBackupLosesNothing()
        checkSymlinkedLogIsNotRotated()
        checkTwoWritersShareOneLog()
        checkHeldLockDefersRotation()
    }

    /// Every line written with this timestamp is 22 bytes plus the message.
    private static let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    private static let lineOverhead = 22

    private static func checkRotationKeepsOneBackupWithoutGaps() {
        withTemporaryLog { logURL in
            // Exactly ten 30-byte lines fit, so this also covers a file that ends right at the cap.
            let cap = 10 * (lineOverhead + 8)
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: Int64(cap))
            expect(writer.backupURL.lastPathComponent == "SayType.log.1")
            let expected = (1...35).map { String(format: "line-%03d", $0) }

            for message in expected[..<10] { writer.write(message, timestamp: timestamp) }
            writer.flush()
            expect(fileSize(logURL) == cap)
            expect(!FileManager.default.fileExists(atPath: writer.backupURL.path))

            // The first of these rotates from a reopened handle, the later ones from an open handle.
            for message in expected[10...] { writer.write(message, timestamp: timestamp) }
            writer.flush()

            expect(fileSize(logURL) <= cap)
            expect(fileSize(writer.backupURL) <= cap)
            expect(messages(in: writer.backupURL) + messages(in: logURL) == Array(expected[20...]))
            expect(messages(in: logURL).count == 5)
            expect(directoryContents(of: logURL) == ["SayType.log", "SayType.log.1"])
        }
    }

    private static func checkRotationCanBeTurnedOff() {
        withTemporaryLog { logURL in
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 0)
            for i in 1...50 { writer.write("line-\(i)", timestamp: timestamp) }
            writer.flush()
            expect(messages(in: logURL).count == 50)
            expect(directoryContents(of: logURL) == ["SayType.log"])
        }
    }

    private static func checkPermissionsAreTightened() {
        withTemporaryLog { logURL in
            createWorldReadableFile(at: logURL, message: "from an earlier version")
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            writer.write("short", timestamp: timestamp)
            writer.flush()
            expect(permissions(logURL) == 0o600)
            expect(!FileManager.default.fileExists(atPath: writer.backupURL.path))

            writer.write(String(repeating: "x", count: 60), timestamp: timestamp)
            writer.flush()
            expect(messages(in: writer.backupURL) == ["from an earlier version", "short"])
            expect(permissions(writer.backupURL) == 0o600)
            expect(permissions(logURL) == 0o600)
        }

        // A log already over the cap is rotated by the first write, before anything is appended.
        withTemporaryLog { logURL in
            createWorldReadableFile(at: logURL, message: String(repeating: "x", count: 200))
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            writer.write("first", timestamp: timestamp)
            writer.flush()
            expect(messages(in: logURL) == ["first"])
            expect(permissions(logURL) == 0o600)
            expect(permissions(writer.backupURL) == 0o600)
        }
    }

    private static func checkOversizedLineIsWrittenWhole() {
        withTemporaryLog { logURL in
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            let oversized = String(repeating: "x", count: 500)

            // An empty file is never rotated, so there is no empty backup.
            writer.write(oversized, timestamp: timestamp)
            writer.flush()
            expect(messages(in: logURL) == [oversized])
            expect(!FileManager.default.fileExists(atPath: writer.backupURL.path))

            writer.write("next", timestamp: timestamp)
            writer.flush()
            expect(messages(in: writer.backupURL) == [oversized])
            expect(messages(in: logURL) == ["next"])
        }
    }

    private static func checkBlockedBackupLosesNothing() {
        withTemporaryLog { logURL in
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            try! FileManager.default.createDirectory(at: writer.backupURL, withIntermediateDirectories: true)
            let expected = (1...50).map { "line-\($0)" }
            for message in expected { writer.write(message, timestamp: timestamp) }

            // flush() closes the descriptor, which would release a leaked lock. Look for one before that.
            let deadline = ContinuousClock.now + .seconds(2)
            while !FileManager.default.fileExists(atPath: logURL.path) || messages(in: logURL) != expected {
                expect(ContinuousClock.now < deadline)
                Thread.sleep(forTimeInterval: 0.01)
            }
            let probe = open(logURL.path, O_RDONLY | O_CLOEXEC)
            expect(probe >= 0)
            expect(flock(probe, LOCK_EX | LOCK_NB) == 0)
            expect(flock(probe, LOCK_UN) == 0)
            close(probe)

            writer.flush()
            expect(messages(in: logURL) == expected)
            expect(try! FileManager.default.contentsOfDirectory(atPath: writer.backupURL.path).isEmpty)

            // Rotation resumes once the path is free.
            try! FileManager.default.removeItem(at: writer.backupURL)
            writer.write("unblocked", timestamp: timestamp)
            writer.flush()
            expect(messages(in: writer.backupURL) == expected)
            expect(messages(in: logURL) == ["unblocked"])
        }
    }

    private static func checkSymlinkedLogIsNotRotated() {
        withTemporaryLog { logURL in
            let targetURL = logURL.deletingLastPathComponent().appendingPathComponent("target.log")
            createWorldReadableFile(at: targetURL, message: "line-0")
            try! FileManager.default.createSymbolicLink(at: logURL, withDestinationURL: targetURL)

            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            for i in 1...20 { writer.write("line-\(i)", timestamp: timestamp) }
            writer.flush()

            expect(messages(in: targetURL) == (0...20).map { "line-\($0)" })
            expect(permissions(targetURL) == 0o600)
            expect((try? FileManager.default.destinationOfSymbolicLink(atPath: logURL.path)) != nil)
            expect(directoryContents(of: logURL) == ["SayType.log", "target.log"])
        }
    }

    private static func checkTwoWritersShareOneLog() {
        // The interleaving differs on every run, so repeat it.
        for _ in 0..<5 {
            withTemporaryLog { logURL in
                let expected = (0..<900).map { String(format: "line-%03d", $0) }
                // Two thirds of the total: the first rotation happens, a second one cannot.
                let cap = Int64(600 * (lineOverhead + 8))
                let writers = (0..<2).map {
                    AsyncFileLogWriter(url: logURL, queueLabel: "com.saytype.checks.shared-\($0)", maxBytes: cap)
                }
                DispatchQueue.concurrentPerform(iterations: writers.count) { index in
                    for line in stride(from: index, to: expected.count, by: writers.count) {
                        writers[index].write(expected[line], timestamp: timestamp)
                    }
                }
                writers.forEach { $0.flush() }

                let backup = messages(in: writers[0].backupURL)
                let live = messages(in: logURL)
                expect(!backup.isEmpty && !live.isEmpty)
                expect((backup + live).sorted() == expected)
                expect(directoryContents(of: logURL) == ["SayType.log", "SayType.log.1"])
            }
        }
    }

    /// Stands in for another app copy that is in the middle of rotating the same log.
    private static func checkHeldLockDefersRotation() {
        withTemporaryLog { logURL in
            let writer = AsyncFileLogWriter(url: logURL, maxBytes: 100)
            let expected = (1...20).map { "line-\($0)" }
            writer.write(expected[0], timestamp: timestamp)
            writer.flush()

            let holder = open(logURL.path, O_RDONLY | O_CLOEXEC)
            expect(holder >= 0)
            expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
            for message in expected[1...] { writer.write(message, timestamp: timestamp) }
            writer.flush()
            expect(messages(in: logURL) == expected)
            expect(!FileManager.default.fileExists(atPath: writer.backupURL.path))

            expect(flock(holder, LOCK_UN) == 0)
            close(holder)
            writer.write("unlocked", timestamp: timestamp)
            writer.flush()
            expect(messages(in: writer.backupURL) == expected)
            expect(messages(in: logURL) == ["unlocked"])
        }
    }

    private static func withTemporaryLog(_ body: (URL) -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-log-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        body(directory.appendingPathComponent("SayType.log", isDirectory: false))
    }

    private static func createWorldReadableFile(at url: URL, message: String) {
        let line = "\(ISO8601DateFormatter().string(from: timestamp)) \(message)\n"
        try! Data(line.utf8).write(to: url)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        expect(permissions(url) == 0o644)
    }

    private static func messages(in url: URL) -> [String] {
        try! String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { String($0.drop { $0 != " " }.dropFirst()) }
    }

    private static func directoryContents(of logURL: URL) -> [String] {
        try! FileManager.default.contentsOfDirectory(atPath: logURL.deletingLastPathComponent().path).sorted()
    }

    private static func fileSize(_ url: URL) -> Int {
        try! FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
    }

    private static func permissions(_ url: URL) -> Int {
        try! FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int
    }
}
