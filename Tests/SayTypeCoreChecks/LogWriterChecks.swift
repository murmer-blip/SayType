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
    }
}
