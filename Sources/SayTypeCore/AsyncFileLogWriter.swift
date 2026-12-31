import Darwin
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
            // Rotation may replace the file without ever leaving its path absent.
            var current = stat()
            var opened = stat()
            if stat(url.path, &current) == 0,
               fstat(fileHandle.fileDescriptor, &opened) == 0,
               current.st_dev == opened.st_dev,
               current.st_ino == opened.st_ino {
                return fileHandle
            }
            closeHandle()
        }

        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        // O_APPEND also handles external truncation without leaving a zero-filled gap.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        fileHandle = handle
        return handle
    }

    private func closeHandle() {
        guard let handle = fileHandle else { return }
        _ = try? handle.close()
        fileHandle = nil
    }
}
