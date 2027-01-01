import Darwin
import Dispatch
import Foundation

/// Asynchronous, serialized file log writer that formats timestamps and appends UTF-8 lines
/// on a dedicated `.utility` serial queue while reusing a single `ISO8601DateFormatter` and `FileHandle`.
/// Rotates itself to a single `<name>.1` backup before a write would exceed `maxBytes`.
public final class AsyncFileLogWriter: @unchecked Sendable {
    public static let defaultMaxBytes: Int64 = 5 * 1024 * 1024

    public let url: URL
    public let backupURL: URL
    public let maxBytes: Int64

    private let queue: DispatchQueue
    private let formatter = ISO8601DateFormatter()
    private var fileHandle: FileHandle?

    public init(
        url: URL,
        queueLabel: String = "com.saytype.applog",
        maxBytes: Int64 = AsyncFileLogWriter.defaultMaxBytes
    ) {
        self.url = url
        self.backupURL = url.appendingPathExtension("1")
        self.maxBytes = maxBytes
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
        guard let handle = ensureFileHandle(forAppending: data.count) else { return false }
        do {
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func ensureFileHandle(forAppending byteCount: Int) -> FileHandle? {
        if let fileHandle {
            // Rotation may replace the file without ever leaving its path absent.
            var opened = stat()
            if fstat(fileHandle.fileDescriptor, &opened) == 0, pathRefersTo(opened) {
                guard shouldRotate(opened, appending: byteCount) else { return fileHandle }
                rotate(fileHandle)
            } else {
                closeHandle()
            }
        }
        if let fileHandle { return fileHandle }

        guard let handle = openHandle() else { return nil }
        var opened = stat()
        if fstat(handle.fileDescriptor, &opened) == 0, shouldRotate(opened, appending: byteCount) {
            rotate(handle)
        }
        return fileHandle ?? openHandle()
    }

    private func pathRefersTo(_ opened: stat) -> Bool {
        var current = stat()
        return stat(url.path, &current) == 0
            && current.st_dev == opened.st_dev
            && current.st_ino == opened.st_ino
    }

    private func shouldRotate(_ opened: stat, appending byteCount: Int) -> Bool {
        maxBytes > 0
            && opened.st_mode & S_IFMT == S_IFREG
            && opened.st_size > 0
            && opened.st_size + Int64(byteCount) > maxBytes
    }

    /// Renames the live file over the backup and drops the handle so the caller opens a fresh file.
    /// Keeps the current handle (and keeps appending) when rotation is not possible.
    private func rotate(_ handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        // Two app copies can share this log. The lock lives on the inode both have open.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, pathRefersTo(opened) else {
            closeHandle() // Another process already rotated it. Closing releases the lock.
            return
        }
        var link = stat()
        guard lstat(url.path, &link) == 0, link.st_mode & S_IFMT == S_IFREG,
              rename(url.path, backupURL.path) == 0 else {
            _ = flock(descriptor, LOCK_UN)
            return
        }
        closeHandle()
    }

    private func openHandle() -> FileHandle? {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // O_APPEND also handles external truncation without leaving a zero-filled gap.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        // O_CREAT's mode does not apply to logs left world-readable by earlier versions.
        _ = fchmod(descriptor, 0o600)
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
