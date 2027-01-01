import Darwin
import Dispatch
import Foundation
import os

/// Writes opt-in developer captures into a private ring buffer on a `.utility` serial queue.
/// Log messages carry file stems, counts and error codes only, never transcript text.
public final class DebugSessionStore: Sendable {
    public struct Limits: Equatable, Sendable {
        public var sessions: Int
        public var audioClips: Int
        /// Captures queued or being written. Bounds retained audio if the disk stalls.
        public var pending: Int

        public init(sessions: Int = 40, audioClips: Int = 15, pending: Int = 4) {
            self.sessions = sessions
            self.audioClips = audioClips
            self.pending = pending
        }
    }

    public static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/SayType/sessions", isDirectory: true)
    }

    public let directory: URL
    public let limits: Limits

    private let queue: DispatchQueue
    private let pendingCount = OSAllocatedUnfairLock(initialState: 0)
    private let log: @Sendable (String) -> Void

    /// `log` may be called from the submitting thread or from the writer queue.
    public init(
        directory: URL = DebugSessionStore.defaultDirectory,
        limits: Limits = Limits(),
        queueLabel: String = "com.saytype.debugcapture",
        log: @escaping @Sendable (String) -> Void
    ) {
        self.directory = directory
        self.limits = limits
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)
        self.log = log
    }

    /// Returns immediately. All stats, encoding, disk writes and pruning happen on the queue.
    public func submit(_ capture: DebugSessionCapture) {
        guard capture.options.isEnabled else { return }
        let accepted = pendingCount.withLock { count -> Bool in
            guard count < limits.pending else { return false }
            count += 1
            return true
        }
        guard accepted else {
            log("debug capture dropped reason=backlog")
            return
        }
        queue.async { [self] in
            persist(capture)
            pendingCount.withLock { $0 -= 1 }
        }
    }

    /// Waits for queued captures. Tests only; never call on the dictation path.
    public func flush() {
        queue.sync {}
    }

    /// `session-20270101T181530.123Z-1a2b3c4d`; fixed width, so name order is time order.
    public static func fileStem(startedAt: Date, id: UUID) -> String {
        let stamp = utcStamp(startedAt, format: "%04d%02d%02dT%02d%02d%02d.%03dZ")
        return "session-\(stamp)-\(id.uuidString.prefix(8).lowercased())"
    }

    /// One integer-millisecond rounding for both the filename and the JSON, so they always agree.
    private static func utcStamp(_ date: Date, format: String) -> String {
        // Clamped to years 0001-9999 so the stamp keeps its width and the conversion cannot trap.
        let rounded = (date.timeIntervalSince1970 * 1000).rounded()
        let milliseconds = rounded.isNaN
            ? 0 : Int64(min(max(rounded, -62_135_596_800_000), 253_402_300_799_999))
        // Floor, not truncate: dates before 1970 must still have a 0...999 remainder.
        var (seconds, remainder) = milliseconds.quotientAndRemainder(dividingBy: 1000)
        if remainder < 0 {
            seconds -= 1
            remainder += 1000
        }
        var time = time_t(seconds)
        var utc = tm()
        gmtime_r(&time, &utc)
        return String(
            format: format,
            utc.tm_year + 1900, utc.tm_mon + 1, utc.tm_mday,
            utc.tm_hour, utc.tm_min, utc.tm_sec, Int32(remainder)
        )
    }

    private func persist(_ capture: DebugSessionCapture) {
        let stem = Self.fileStem(startedAt: capture.record.startedAt, id: capture.record.id)
        do {
            try prepareDirectory()
            // Prune even when a write fails, so repeated failures cannot grow the directory.
            let written = Result { try writeFiles(capture, stem: stem) }
            try prune()
            let wroteAudio = try written.get()
            log("debug capture saved \(stem) json=\(capture.options.sessions) wav=\(wroteAudio)")
        } catch {
            // Never log the error itself: an encoding error can describe the values it rejected.
            let code = (error as? POSIXError).map { "errno=\($0.code.rawValue)" } ?? "type=\(type(of: error))"
            log("debug capture failed \(code)")
        }
    }

    /// Returns whether a WAV was written.
    private func writeFiles(_ capture: DebugSessionCapture, stem: String) throws -> Bool {
        let wavName = capture.options.audio && !capture.samples.isEmpty ? "\(stem).wav" : nil
        if let wavName {
            try writePrivate(PCM16WAV.encode(capture.samples), named: wavName)
        }
        if capture.options.sessions {
            var record = capture.record
            record.audio = capture.samples.isEmpty ? nil : Self.audioStats(capture.samples, file: wavName)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var container = encoder.singleValueContainer()
                try container.encode(Self.utcStamp(date, format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ"))
            }
            try writePrivate(encoder.encode(record), named: "\(stem).json")
        }
        return wavName != nil
    }

    private static func audioStats(_ samples: [Float], file: String?) -> DebugSessionRecord.Audio {
        var sumOfSquares = 0.0
        var peak: Float = 0
        var clipped = 0
        for sample in samples {
            guard sample.isFinite else { clipped += 1; continue }
            let magnitude = abs(sample)
            peak = max(peak, magnitude)
            if magnitude > 1 { clipped += 1 }
            sumOfSquares += Double(sample) * Double(sample)
        }
        return DebugSessionRecord.Audio(
            sampleRate: 16_000,
            sampleCount: samples.count,
            durationSeconds: Double(samples.count) / 16_000,
            rms: samples.isEmpty ? 0 : (sumOfSquares / Double(samples.count)).squareRoot(),
            peak: Double(peak),
            clippedSamples: clipped,
            file: file
        )
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw Self.posixError() }
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { throw Self.posixError() }
        // Never follow a symlink or write into a directory owned by someone else.
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw POSIXError(.ENOTDIR) }
        if info.st_mode & 0o777 != 0o700, chmod(directory.path, 0o700) != 0 { throw Self.posixError() }
    }

    /// The file is 0600 from creation and appears under its final name only when complete.
    private func writePrivate(_ data: Data, named name: String) throws {
        let destination = directory.appendingPathComponent(name).path
        let temporary = directory.appendingPathComponent(".\(name).tmp").path
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.posixError() }
        do {
            defer { close(descriptor) }
            guard fchmod(descriptor, 0o600) == 0 else { throw Self.posixError() }
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw Self.posixError()
                    }
                    guard written > 0 else { throw POSIXError(.EIO) }
                    offset += written
                }
            }
        } catch {
            unlink(temporary)
            throw error
        }
        guard rename(temporary, destination) == 0 else {
            let error = Self.posixError()
            unlink(temporary)
            throw error
        }
    }

    /// Deletes only files this type created; anything else in the directory is left alone.
    private func prune() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        for name in names where name.hasPrefix(".session-") && name.hasSuffix(".tmp") {
            unlink(directory.appendingPathComponent(name).path) // Left by a crash mid-write.
        }
        for (suffix, limit) in [(".json", limits.sessions), (".wav", limits.audioClips)] {
            let owned = names.filter { $0.hasSuffix(suffix) && Self.isOwnedName($0) }.sorted()
            for name in owned.dropLast(max(0, limit)) {
                unlink(directory.appendingPathComponent(name).path)
            }
        }
    }

    private static func isOwnedName(_ name: String) -> Bool {
        name.wholeMatch(of: /session-[0-9]{8}T[0-9]{6}\.[0-9]{3}Z-[0-9a-f]{8}\.(json|wav)/) != nil
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
