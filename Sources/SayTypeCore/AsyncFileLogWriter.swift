import Dispatch
import Foundation

/// Asynchronous, serialized file log writer that formats timestamps and appends UTF-8 lines
/// on a dedicated `.utility` serial queue while reusing a single `ISO8601DateFormatter` and `FileHandle`.
public final class AsyncFileLogWriter: @unchecked Sendable {
    public let url: URL

    private let queue: DispatchQueue
    private let formatter = ISO8601DateFormatter()
    private var fileHandle: FileHandle?

    public init(url: URL, queueLabel: String = "com.saytype.applog") {
        self.url = url
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)
    }

    deinit {
        closeHandle()
    }

    public func write(_ message: String, timestamp: Date = Date()) {
        queue.async { [self] in
            appendLine(message, timestamp: timestamp)
        }
    }

    public func flush() {
        queue.sync {
            closeHandle()
        }
    }

    private func appendLine(_ message: String, timestamp: Date) {
        let line = "\(formatter.string(from: timestamp)) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if fileHandle != nil && !FileManager.default.fileExists(atPath: url.path) {
            closeHandle()
        }

        if writeData(data) {
            return
        }

        // Recover once if the handle was invalidated by external rotation or deletion.
        closeHandle()
        _ = writeData(data)
    }

    private func writeData(_ data: Data) -> Bool {
        guard let handle = ensureFileHandle() else { return false }
        do {
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func ensureFileHandle() -> FileHandle? {
        if let fileHandle {
            return fileHandle
        }

        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }

        guard let handle = try? FileHandle(forWritingTo: url) else {
            return nil
        }
        _ = try? handle.seekToEnd()
        fileHandle = handle
        return handle
    }

    private func closeHandle() {
        guard let handle = fileHandle else { return }
        _ = try? handle.close()
        fileHandle = nil
    }
}
