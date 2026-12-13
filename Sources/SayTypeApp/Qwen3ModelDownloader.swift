import CryptoKit
import Foundation
import SayTypeCore

@MainActor
final class Qwen3ModelDownloader {
    enum DownloadState: Equatable, Sendable {
        case idle
        case downloading(fraction: Double)
        case failed(message: String)
    }

    private static let staleStagingMaxAge: TimeInterval = 24 * 60 * 60
    private nonisolated static let verificationChunkSize = 1_048_576

    private let modelsDirectory: URL
    private let defaults: UserDefaults
    private let fileManager: FileManager

    private var downloadTask: Task<Void, Never>?
    private var teardownTask: Task<Void, Never>?
    private var activeGeneration: UInt64 = 0
    private var teardownGeneration: UInt64 = 0

    private(set) var state: DownloadState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    var onStateChange: ((DownloadState) -> Void)?

    var modelDirectory: URL {
        modelsDirectory.appendingPathComponent(Qwen3ModelManifest.modelDirectoryName, isDirectory: true)
    }

    var stagingDirectory: URL {
        modelsDirectory.appendingPathComponent(Qwen3ModelManifest.stagingDirectoryName, isDirectory: true)
    }

    var isModelInstalled: Bool {
        Qwen3ModelManifest.isModelInstalled(at: modelDirectory, fileManager: fileManager)
    }

    init(modelsDirectory: URL? = nil, defaults: UserDefaults = .standard, fileManager: FileManager = .default) {
        self.modelsDirectory = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        self.defaults = defaults
        self.fileManager = fileManager
    }

    isolated deinit {
        downloadTask?.cancel()
    }

    func startDownload(onCompleted: @escaping () -> Void) {
        if case .downloading = state { return }
        if isModelInstalled {
            state = .idle
            onCompleted()
            return
        }
        guard hasSufficientDiskSpace() else {
            let message = Qwen3DownloaderError.insufficientDiskSpace.localizedDescription
            AppLog.write("qwen3 download blocked: \(message)")
            state = .failed(message: message)
            return
        }

        activeGeneration &+= 1
        let generation = activeGeneration
        let baseURL = Qwen3ModelManifest.baseURL(in: defaults)
        let (modelsDir, stagingDir, modelDir) = (modelsDirectory, stagingDirectory, modelDirectory)
        let (pendingTeardown, previousDownload) = (teardownTask, downloadTask)

        let initialFraction = pendingTeardown == nil
            ? StagedProgressTracker.stagedFraction(in: stagingDir, fileManager: fileManager)
            : 0
        state = .downloading(fraction: initialFraction)
        AppLog.write("qwen3 download started baseURL=\(baseURL.absoluteString)")

        let reportProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.activeGeneration == generation, case .downloading = self.state else { return }
                self.state = .downloading(fraction: fraction)
            }
        }

        downloadTask = Task { [weak self] in
            do {
                await pendingTeardown?.value
                await previousDownload?.value
                try Task.checkCancellation()
                try await Self.runPipeline(baseURL: baseURL, modelsDirectory: modelsDir, onProgress: reportProgress)
                guard let self, self.activeGeneration == generation, !Task.isCancelled else { return }
                self.downloadTask = nil
                self.state = .idle
                AppLog.write("qwen3 download completed directory=\(modelDir.path)")
                onCompleted()
            } catch is CancellationError {
                guard let self, self.activeGeneration == generation else { return }
                self.downloadTask = nil
                self.state = .idle
            } catch {
                guard let self, self.activeGeneration == generation else { return }
                self.downloadTask = nil
                AppLog.write("qwen3 download failed: \(error.localizedDescription)")
                self.state = .failed(message: error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        activeGeneration &+= 1
        let (previousDownload, previousTeardown, stagingDir) = (downloadTask, teardownTask, stagingDirectory)
        downloadTask = nil
        previousDownload?.cancel()
        state = .idle

        let cleanupStaging: (FileManager) -> Void = { fm in
            if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
            AppLog.write("qwen3 download cancelled and staging directory removed")
        }
        guard previousDownload != nil || previousTeardown != nil else {
            cleanupStaging(fileManager)
            return
        }

        teardownGeneration &+= 1
        let gen = teardownGeneration
        teardownTask = Task { [weak self] in
            await previousTeardown?.value
            await previousDownload?.value
            cleanupStaging(self?.fileManager ?? .default)
            if let self, self.teardownGeneration == gen { self.teardownTask = nil }
        }
    }

    func removeInstalledModel() throws {
        guard fileManager.fileExists(atPath: modelDirectory.path) else { return }
        try fileManager.removeItem(at: modelDirectory)
        AppLog.write("qwen3 installed model removed directory=\(modelDirectory.path)")
    }

    static func sweepStaleStagingDirectories(
        in modelsDirectory: URL? = nil,
        olderThan maxAge: TimeInterval = staleStagingMaxAge,
        fileManager: FileManager = .default
    ) {
        let root = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        guard let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for entry in entries where entry.lastPathComponent.hasSuffix(".downloading") {
            let children = (try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let latestModDate = ([entry] + children)
                .compactMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
                .max()
            guard let latestModDate, latestModDate < cutoff else { continue }
            do {
                try fileManager.removeItem(at: entry)
                AppLog.write("qwen3 swept stale staging directory=\(entry.lastPathComponent)")
            } catch {
                AppLog.write("qwen3 failed sweeping staging directory=\(entry.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private func hasSufficientDiskSpace() -> Bool {
        var candidate = modelsDirectory
        while !fileManager.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path {
                candidate = fileManager.homeDirectoryForCurrentUser
                break
            }
            candidate = parent
        }
        guard let available = (try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage else { return true }
        return available >= Qwen3ModelManifest.minimumFreeDiskBytes
    }

    private nonisolated static func runPipeline(
        baseURL: URL,
        modelsDirectory: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let stagingDirectory = modelsDirectory.appendingPathComponent(Qwen3ModelManifest.stagingDirectoryName, isDirectory: true)
        let modelDirectory = modelsDirectory.appendingPathComponent(Qwen3ModelManifest.modelDirectoryName, isDirectory: true)
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        let progress = StagedProgressTracker(stagingDirectory: stagingDirectory, fileManager: fm, onProgress: onProgress)

        for spec in Qwen3ModelManifest.files {
            try Task.checkCancellation()
            let finalURL = stagingDirectory.appendingPathComponent(spec.filename, isDirectory: false)
            let partURL = stagingDirectory.appendingPathComponent("\(spec.filename).part", isDirectory: false)

            if let existingFinal = regularFileSize(at: finalURL, fileManager: fm) {
                if existingFinal == spec.expectedBytes {
                    if !Task.isCancelled, fm.fileExists(atPath: partURL.path) { try? fm.removeItem(at: partURL) }
                    progress.update(filename: spec.filename, bytes: spec.expectedBytes)
                    continue
                } else if !Task.isCancelled {
                    try? fm.removeItem(at: finalURL)
                }
            }

            if let existingPart = regularFileSize(at: partURL, fileManager: fm) {
                if existingPart == spec.expectedBytes {
                    try fm.moveItem(at: partURL, to: finalURL)
                    progress.update(filename: spec.filename, bytes: spec.expectedBytes)
                    continue
                } else if existingPart > spec.expectedBytes, !Task.isCancelled {
                    try? fm.removeItem(at: partURL)
                }
            }

            let url = baseURL.appendingPathComponent(spec.filename, isDirectory: false)
            let initialOffset = regularFileSize(at: partURL, fileManager: fm) ?? 0
            do {
                try await SingleFileDownloadController(spec: spec, partURL: partURL, resumeOffset: initialOffset, progress: progress).run(url: url)
            } catch Qwen3DownloaderError.httpStatus(code: 416, filename: _) where initialOffset > 0 {
                try Task.checkCancellation()
                try? fm.removeItem(at: partURL)
                progress.update(filename: spec.filename, bytes: 0, force: true)
                try await SingleFileDownloadController(spec: spec, partURL: partURL, resumeOffset: 0, progress: progress).run(url: url)
            }

            try Task.checkCancellation()
            let finalSize = regularFileSize(at: partURL, fileManager: fm) ?? 0
            guard finalSize == spec.expectedBytes else {
                if finalSize > spec.expectedBytes, !Task.isCancelled { try? fm.removeItem(at: partURL) }
                throw Qwen3DownloaderError.incompleteTransfer(filename: spec.filename, received: finalSize, expected: spec.expectedBytes)
            }

            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partURL, to: finalURL)
            progress.update(filename: spec.filename, bytes: spec.expectedBytes, force: true)
        }

        // Verify exact byte size AND streaming SHA256 for all files before finalizing.
        for spec in Qwen3ModelManifest.files {
            try Task.checkCancellation()
            let stagedURL = stagingDirectory.appendingPathComponent(spec.filename, isDirectory: false)
            guard try verifyFile(at: stagedURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                if !Task.isCancelled { try? fm.removeItem(at: stagedURL) }
                throw Qwen3DownloaderError.integrityMismatch(filename: spec.filename)
            }
        }

        try Task.checkCancellation()

        // Atomically promote staging directory into final model directory.
        try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: modelDirectory.path) {
            _ = try fm.replaceItemAt(modelDirectory, withItemAt: stagingDirectory)
        } else {
            try fm.moveItem(at: stagingDirectory, to: modelDirectory)
        }
    }

    private nonisolated static func verifyFile(at url: URL, expectedBytes: Int64, expectedSHA256: String) throws -> Bool {
        try Task.checkCancellation()
        guard let size = regularFileSize(at: url, fileManager: .default), size == expectedBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalRead: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let bytesRead: Int = try autoreleasepool {
                    guard let chunk = try handle.read(upToCount: verificationChunkSize), !chunk.isEmpty else {
                        return 0
                    }
                    hasher.update(data: chunk)
                    return chunk.count
                }
                if bytesRead == 0 { break }
                totalRead += Int64(bytesRead)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
        guard totalRead == expectedBytes else { return false }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == expectedSHA256.lowercased()
    }
}

private func regularFileSize(at url: URL, fileManager: FileManager) -> Int64? {
    guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
          (attrs[.type] as? FileAttributeType) == .typeRegular,
          let size = attrs[.size] as? NSNumber else { return nil }
    return size.int64Value
}

private final class StagedProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let onProgress: @Sendable (Double) -> Void
    private var bytesByFile: [String: Int64]
    private var lastReportedTime = ContinuousClock.now - .seconds(1)
    private var lastReportedFraction: Double = -1

    init(stagingDirectory: URL, fileManager: FileManager, onProgress: @escaping @Sendable (Double) -> Void) {
        self.bytesByFile = Self.scanStagedBytes(in: stagingDirectory, fileManager: fileManager)
        self.onProgress = onProgress
    }

    static func stagedFraction(in stagingDir: URL, fileManager: FileManager) -> Double {
        guard Qwen3ModelManifest.totalBytes > 0 else { return 0 }
        let completed = scanStagedBytes(in: stagingDir, fileManager: fileManager).values.reduce(Int64(0), +)
        return min(1.0, max(0.0, Double(completed) / Double(Qwen3ModelManifest.totalBytes)))
    }

    private static func scanStagedBytes(in stagingDir: URL, fileManager: FileManager) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: Qwen3ModelManifest.files.map { spec in
            let finalURL = stagingDir.appendingPathComponent(spec.filename, isDirectory: false)
            if let size = regularFileSize(at: finalURL, fileManager: fileManager), size == spec.expectedBytes {
                return (spec.filename, size)
            }
            let partURL = stagingDir.appendingPathComponent("\(spec.filename).part", isDirectory: false)
            if let size = regularFileSize(at: partURL, fileManager: fileManager), size <= spec.expectedBytes {
                return (spec.filename, size)
            }
            return (spec.filename, 0)
        })
    }

    func update(filename: String, bytes: Int64, force: Bool = false) {
        guard Qwen3ModelManifest.totalBytes > 0 else { return }
        let now = ContinuousClock.now
        let emitted: Double? = lock.withLock {
            bytesByFile[filename] = max(0, bytes)
            let completed = bytesByFile.values.reduce(Int64(0), +)
            let clamped = min(1.0, max(0.0, Double(completed) / Double(Qwen3ModelManifest.totalBytes)))
            guard force || lastReportedFraction < 0
                || abs(clamped - lastReportedFraction) >= 0.005
                || lastReportedTime.duration(to: now) >= .milliseconds(50) else { return nil }
            lastReportedTime = now
            lastReportedFraction = clamped
            return clamped
        }
        if let emitted { onProgress(emitted) }
    }
}

private final class SingleFileDownloadController: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let spec: Qwen3ModelFileSpec
    private let partURL: URL
    private let resumeOffset: Int64
    private let progress: StagedProgressTracker

    private let lock = NSLock()
    private var isCancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var failureOverride: Error?

    // Accessed exclusively on the serial delegateQueue.
    private var fileHandle: FileHandle?
    private var receivedBytes: Int64 = 0

    private var cancelled: Bool { lock.withLock { isCancelled } }

    init(spec: Qwen3ModelFileSpec, partURL: URL, resumeOffset: Int64, progress: StagedProgressTracker) {
        self.spec = spec
        self.partURL = partURL
        self.resumeOffset = resumeOffset
        self.progress = progress
    }

    func run(url: URL) async throws {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if resumeOffset > 0 { request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range") }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyCancelled: Bool = lock.withLock {
                    if isCancelled { return true }
                    self.continuation = continuation

                    let config = URLSessionConfiguration.ephemeral
                    config.waitsForConnectivity = false
                    config.timeoutIntervalForRequest = 60
                    config.timeoutIntervalForResource = 3600

                    let queue = OperationQueue()
                    queue.name = "com.saytype.qwen3.download"
                    queue.maxConcurrentOperationCount = 1

                    let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                    let dataTask = session.dataTask(with: request)
                    self.session = session
                    self.task = dataTask
                    dataTask.resume()
                    return false
                }
                if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let (activeSession, activeTask) = lock.withLock { () -> (URLSession?, URLSessionDataTask?) in
                isCancelled = true
                return (session, task)
            }
            activeTask?.cancel()
            activeSession?.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !cancelled else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            recordFailure(Qwen3DownloaderError.invalidHTTPResponse(filename: spec.filename))
            completionHandler(.cancel)
            return
        }

        do {
            switch (http.statusCode, resumeOffset > 0) {
            case (206, true):
                let rangeHeader = http.value(forHTTPHeaderField: "Content-Range")?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard let rangeHeader, rangeHeader.hasPrefix("bytes \(resumeOffset)-") else {
                    if !cancelled { try? FileManager.default.removeItem(at: partURL) }
                    recordFailure(Qwen3DownloaderError.invalidHTTPResponse(filename: spec.filename))
                    completionHandler(.cancel)
                    return
                }
                guard !cancelled else { completionHandler(.cancel); return }
                try openPartFile(resumeAt: resumeOffset)
                receivedBytes = resumeOffset
                progress.update(filename: spec.filename, bytes: receivedBytes, force: true)
                completionHandler(.allow)
            case (200, _):
                guard !cancelled else { completionHandler(.cancel); return }
                try openPartFile(resumeAt: nil)
                receivedBytes = 0
                progress.update(filename: spec.filename, bytes: 0, force: true)
                completionHandler(.allow)
            default:
                recordFailure(Qwen3DownloaderError.httpStatus(code: http.statusCode, filename: spec.filename))
                completionHandler(.cancel)
            }
        } catch {
            recordFailure(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cancelled, let fileHandle else { return }
        do {
            let nextTotal = receivedBytes + Int64(data.count)
            if nextTotal > spec.expectedBytes {
                closeHandle()
                if !cancelled { try? FileManager.default.removeItem(at: partURL) }
                recordFailure(Qwen3DownloaderError.oversizedResponse(filename: spec.filename))
                dataTask.cancel()
                return
            }
            try fileHandle.write(contentsOf: data)
            receivedBytes = nextTotal
            progress.update(filename: spec.filename, bytes: receivedBytes)
        } catch {
            recordFailure(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error: error, shouldInvalidateSession: true)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        finish(error: error ?? CancellationError(), shouldInvalidateSession: false)
    }

    private func finish(error: Error?, shouldInvalidateSession: Bool) {
        closeHandle()
        let (wasCancelled, overrideError, activeContinuation, activeSession) = lock.withLock {
            let snapshot = (isCancelled, failureOverride, continuation, session)
            (continuation, session, task) = (nil, nil, nil)
            return snapshot
        }
        if shouldInvalidateSession { activeSession?.finishTasksAndInvalidate() }

        guard let activeContinuation else { return }
        if wasCancelled {
            activeContinuation.resume(throwing: CancellationError())
        } else if let overrideError {
            activeContinuation.resume(throwing: overrideError)
        } else if let error {
            let nsError = error as NSError
            let resolved: Error = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
                ? CancellationError() : error
            activeContinuation.resume(throwing: resolved)
        } else {
            activeContinuation.resume(returning: ())
        }
    }

    private func openPartFile(resumeAt offset: Int64?) throws {
        closeHandle()
        if let offset {
            let handle = try FileHandle(forWritingTo: partURL)
            try handle.truncate(atOffset: UInt64(offset))
            try handle.seekToEnd()
            fileHandle = handle
        } else {
            let fm = FileManager.default
            if fm.fileExists(atPath: partURL.path) { try fm.removeItem(at: partURL) }
            fm.createFile(atPath: partURL.path, contents: nil)
            fileHandle = try FileHandle(forWritingTo: partURL)
        }
    }

    private func closeHandle() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func recordFailure(_ error: Error) {
        closeHandle()
        lock.withLock { if failureOverride == nil { failureOverride = error } }
    }
}

private enum Qwen3DownloaderError: LocalizedError {
    case insufficientDiskSpace
    case invalidHTTPResponse(filename: String)
    case httpStatus(code: Int, filename: String)
    case oversizedResponse(filename: String)
    case incompleteTransfer(filename: String, received: Int64, expected: Int64)
    case integrityMismatch(filename: String)

    var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace: "Not enough free disk space. Need at least 1.5 GB available."
        case let .invalidHTTPResponse(filename): "Unexpected server response while downloading \(filename)."
        case let .httpStatus(code, filename): "Download failed (HTTP \(code)) for \(filename)."
        case let .oversizedResponse(filename): "Download size exceeded expected size for \(filename)."
        case let .incompleteTransfer(filename, _, _): "Download of \(filename) was interrupted. Try again to resume."
        case let .integrityMismatch(filename): "Downloaded file \(filename) failed integrity verification. Please try again."
        }
    }
}
