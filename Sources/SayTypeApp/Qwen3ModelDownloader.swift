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
    private var activeGeneration: UInt64 = 0

    private(set) var state: DownloadState = .idle {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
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

    init(
        modelsDirectory: URL? = nil,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.modelsDirectory = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        self.defaults = defaults
        self.fileManager = fileManager
    }

    func startDownload(onCompleted: @escaping () -> Void) {
        if case .downloading = state {
            return
        }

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
        let stagingDir = stagingDirectory
        let modelDir = modelDirectory
        let modelsDir = modelsDirectory
        let files = Qwen3ModelManifest.files
        let downloadSpecs: [(spec: Qwen3ModelFileSpec, url: URL)] = files.map { spec in
            (spec: spec, url: Qwen3ModelManifest.downloadURL(for: spec, in: defaults))
        }

        let initialFraction = Self.existingStagedFraction(in: stagingDir, files: files)
        state = .downloading(fraction: initialFraction)
        AppLog.write("qwen3 download started baseURL=\(Qwen3ModelManifest.baseURL(in: defaults).absoluteString)")

        let reportProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.activeGeneration == generation else { return }
                if case .downloading = self.state {
                    self.state = .downloading(fraction: fraction)
                }
            }
        }

        downloadTask = Task { [weak self] in
            do {
                try await Self.performDownloadPipeline(
                    specs: downloadSpecs,
                    modelsDirectory: modelsDir,
                    stagingDirectory: stagingDir,
                    modelDirectory: modelDir,
                    onProgress: reportProgress
                )

                guard let self, self.activeGeneration == generation, !Task.isCancelled else {
                    return
                }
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
                let message = Self.userFacingMessage(for: error)
                AppLog.write("qwen3 download failed: \(message)")
                self.state = .failed(message: message)
            }
        }
    }

    func cancelDownload() {
        activeGeneration &+= 1
        downloadTask?.cancel()
        downloadTask = nil

        if fileManager.fileExists(atPath: stagingDirectory.path) {
            try? fileManager.removeItem(at: stagingDirectory)
        }

        state = .idle
        AppLog.write("qwen3 download cancelled and staging directory removed")
    }

    func removeInstalledModel() throws {
        guard fileManager.fileExists(atPath: modelDirectory.path) else {
            return
        }
        try fileManager.removeItem(at: modelDirectory)
        AppLog.write("qwen3 installed model removed directory=\(modelDirectory.path)")
    }

    static func sweepStaleStagingDirectories(
        in modelsDirectory: URL? = nil,
        olderThan maxAge: TimeInterval = staleStagingMaxAge,
        fileManager: FileManager = .default
    ) {
        let root = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-maxAge)
        for entry in entries where entry.lastPathComponent.hasSuffix(".downloading") {
            let latestModDate = mostRecentModificationDate(in: entry, fileManager: fileManager)
            if let latestModDate, latestModDate < cutoff {
                do {
                    try fileManager.removeItem(at: entry)
                    AppLog.write("qwen3 swept stale staging directory=\(entry.lastPathComponent)")
                } catch {
                    AppLog.write("qwen3 failed sweeping staging directory=\(entry.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
    }

    private func hasSufficientDiskSpace() -> Bool {
        let probeURL = existingAncestor(of: modelsDirectory)
        guard let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return true
        }
        return available >= Qwen3ModelManifest.minimumFreeDiskBytes
    }

    private func existingAncestor(of url: URL) -> URL {
        var candidate = url
        while !fileManager.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path {
                return fileManager.homeDirectoryForCurrentUser
            }
            candidate = parent
        }
        return candidate
    }

    private static func mostRecentModificationDate(in directory: URL, fileManager: FileManager) -> Date? {
        var latest = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let children = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) {
            for child in children {
                if let childDate = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                    if let currentLatest = latest {
                        if childDate > currentLatest {
                            latest = childDate
                        }
                    } else {
                        latest = childDate
                    }
                }
            }
        }
        return latest
    }

    private static func existingStagedFraction(in stagingDir: URL, files: [Qwen3ModelFileSpec]) -> Double {
        let fileManager = FileManager.default
        var bytes: Int64 = 0
        for spec in files {
            let finalURL = stagingDir.appendingPathComponent(spec.filename, isDirectory: false)
            if let size = regularFileSize(at: finalURL, fileManager: fileManager), size == spec.expectedBytes {
                bytes += size
                continue
            }
            let partURL = stagingDir.appendingPathComponent("\(spec.filename).part", isDirectory: false)
            if let size = regularFileSize(at: partURL, fileManager: fileManager), size <= spec.expectedBytes {
                bytes += size
            }
        }
        guard Qwen3ModelManifest.totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytes) / Double(Qwen3ModelManifest.totalBytes)))
    }

    private nonisolated static func regularFileSize(at url: URL, fileManager: FileManager) -> Int64? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular,
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    private nonisolated static func performDownloadPipeline(
        specs: [(spec: Qwen3ModelFileSpec, url: URL)],
        modelsDirectory: URL,
        stagingDirectory: URL,
        modelDirectory: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        var completedBytesBeforeCurrent: Int64 = 0
        let totalBytes = Qwen3ModelManifest.totalBytes
        let progressLimiter = ProgressThrottle(onProgress: onProgress)

        for entry in specs {
            try Task.checkCancellation()
            let spec = entry.spec
            let finalStagedURL = stagingDirectory.appendingPathComponent(spec.filename, isDirectory: false)
            let partURL = stagingDirectory.appendingPathComponent("\(spec.filename).part", isDirectory: false)

            if let existingFinalSize = regularFileSize(at: finalStagedURL, fileManager: fileManager) {
                if existingFinalSize == spec.expectedBytes {
                    completedBytesBeforeCurrent += spec.expectedBytes
                    progressLimiter.report(
                        fraction: Double(completedBytesBeforeCurrent) / Double(totalBytes),
                        force: true
                    )
                    continue
                } else {
                    try? fileManager.removeItem(at: finalStagedURL)
                }
            }

            if let existingPartSize = regularFileSize(at: partURL, fileManager: fileManager) {
                if existingPartSize == spec.expectedBytes {
                    try fileManager.moveItem(at: partURL, to: finalStagedURL)
                    completedBytesBeforeCurrent += spec.expectedBytes
                    progressLimiter.report(
                        fraction: Double(completedBytesBeforeCurrent) / Double(totalBytes),
                        force: true
                    )
                    continue
                } else if existingPartSize > spec.expectedBytes {
                    try? fileManager.removeItem(at: partURL)
                }
            }

            try await downloadSingleFile(
                spec: spec,
                url: entry.url,
                partURL: partURL,
                finalStagedURL: finalStagedURL,
                completedBytesBeforeCurrent: completedBytesBeforeCurrent,
                totalBytes: totalBytes,
                progressLimiter: progressLimiter
            )

            completedBytesBeforeCurrent += spec.expectedBytes
            progressLimiter.report(
                fraction: Double(completedBytesBeforeCurrent) / Double(totalBytes),
                force: true
            )
        }

        try Task.checkCancellation()

        // Verify exact byte size AND streaming SHA256 for all 5 files before finalizing.
        for entry in specs {
            try Task.checkCancellation()
            let spec = entry.spec
            let stagedURL = stagingDirectory.appendingPathComponent(spec.filename, isDirectory: false)
            guard verifyFile(at: stagedURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                try? fileManager.removeItem(at: stagedURL)
                throw Qwen3DownloaderError.integrityMismatch(filename: spec.filename)
            }
        }

        try Task.checkCancellation()

        // Atomically promote staging directory into final model directory.
        try fileManager.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: modelDirectory.path) {
            _ = try fileManager.replaceItemAt(modelDirectory, withItemAt: stagingDirectory)
        } else {
            try fileManager.moveItem(at: stagingDirectory, to: modelDirectory)
        }
    }

    private nonisolated static func downloadSingleFile(
        spec: Qwen3ModelFileSpec,
        url: URL,
        partURL: URL,
        finalStagedURL: URL,
        completedBytesBeforeCurrent: Int64,
        totalBytes: Int64,
        progressLimiter: ProgressThrottle
    ) async throws {
        let fileManager = FileManager.default
        let initialOffset = regularFileSize(at: partURL, fileManager: fileManager) ?? 0

        do {
            try await streamFile(
                spec: spec,
                url: url,
                partURL: partURL,
                resumeOffset: initialOffset,
                completedBytesBeforeCurrent: completedBytesBeforeCurrent,
                totalBytes: totalBytes,
                progressLimiter: progressLimiter
            )
        } catch Qwen3DownloaderError.httpStatus(code: 416, filename: _) where initialOffset > 0 {
            try? fileManager.removeItem(at: partURL)
            try await streamFile(
                spec: spec,
                url: url,
                partURL: partURL,
                resumeOffset: 0,
                completedBytesBeforeCurrent: completedBytesBeforeCurrent,
                totalBytes: totalBytes,
                progressLimiter: progressLimiter
            )
        }

        let finalSize = regularFileSize(at: partURL, fileManager: fileManager) ?? 0
        guard finalSize == spec.expectedBytes else {
            if finalSize > spec.expectedBytes {
                try? fileManager.removeItem(at: partURL)
            }
            throw Qwen3DownloaderError.incompleteTransfer(
                filename: spec.filename,
                received: finalSize,
                expected: spec.expectedBytes
            )
        }

        if fileManager.fileExists(atPath: finalStagedURL.path) {
            try fileManager.removeItem(at: finalStagedURL)
        }
        try fileManager.moveItem(at: partURL, to: finalStagedURL)
    }

    private nonisolated static func streamFile(
        spec: Qwen3ModelFileSpec,
        url: URL,
        partURL: URL,
        resumeOffset: Int64,
        completedBytesBeforeCurrent: Int64,
        totalBytes: Int64,
        progressLimiter: ProgressThrottle
    ) async throws {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        let controller = SingleFileDownloadController(
            spec: spec,
            partURL: partURL,
            requestedResumeOffset: resumeOffset,
            completedBytesBeforeCurrent: completedBytesBeforeCurrent,
            totalBytes: totalBytes,
            progressLimiter: progressLimiter
        )

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                controller.start(request: request, continuation: continuation)
            }
        } onCancel: {
            controller.cancel()
        }
    }

    private nonisolated static func verifyFile(
        at url: URL,
        expectedBytes: Int64,
        expectedSHA256: String
    ) -> Bool {
        guard let size = regularFileSize(at: url, fileManager: .default),
              size == expectedBytes,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalRead: Int64 = 0
        while true {
            guard let chunk = try? handle.read(upToCount: verificationChunkSize) else {
                return false
            }
            if chunk.isEmpty {
                break
            }
            hasher.update(data: chunk)
            totalRead += Int64(chunk.count)
        }

        guard totalRead == expectedBytes else {
            return false
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == expectedSHA256.lowercased()
    }

    private nonisolated static func userFacingMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let onProgress: @Sendable (Double) -> Void
    private var lastReportedTime = ContinuousClock.now - .seconds(1)
    private var lastReportedFraction: Double = -1

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func report(fraction rawFraction: Double, force: Bool = false) {
        let clamped = min(1.0, max(0.0, rawFraction))
        let now = ContinuousClock.now

        lock.lock()
        let elapsed = lastReportedTime.duration(to: now)
        let shouldEmit = force
            || lastReportedFraction < 0
            || abs(clamped - lastReportedFraction) >= 0.005
            || elapsed >= .milliseconds(50)
        if shouldEmit {
            lastReportedTime = now
            lastReportedFraction = clamped
        }
        lock.unlock()

        if shouldEmit {
            onProgress(clamped)
        }
    }
}

private final class SingleFileDownloadController: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let spec: Qwen3ModelFileSpec
    private let partURL: URL
    private let requestedResumeOffset: Int64
    private let completedBytesBeforeCurrent: Int64
    private let totalBytes: Int64
    private let progressLimiter: ProgressThrottle

    private let lock = NSLock()
    private var isCancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var failureOverride: Error?

    // Accessed exclusively on the serial delegateQueue.
    private var fileHandle: FileHandle?
    private var receivedBytesForFile: Int64 = 0

    init(
        spec: Qwen3ModelFileSpec,
        partURL: URL,
        requestedResumeOffset: Int64,
        completedBytesBeforeCurrent: Int64,
        totalBytes: Int64,
        progressLimiter: ProgressThrottle
    ) {
        self.spec = spec
        self.partURL = partURL
        self.requestedResumeOffset = requestedResumeOffset
        self.completedBytesBeforeCurrent = completedBytesBeforeCurrent
        self.totalBytes = totalBytes
        self.progressLimiter = progressLimiter
    }

    func start(request: URLRequest, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }

        self.continuation = continuation
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600

        let queue = OperationQueue()
        queue.name = "com.saytype.qwen3.download"
        queue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let dataTask = session.dataTask(with: request)
        self.session = session
        self.task = dataTask
        lock.unlock()

        dataTask.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeSession = session
        let activeTask = task
        lock.unlock()

        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if checkCancelled() {
            completionHandler(.cancel)
            return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            failAndCancel(
                Qwen3DownloaderError.invalidHTTPResponse(filename: spec.filename),
                completionHandler: completionHandler
            )
            return
        }

        do {
            if requestedResumeOffset > 0 && httpResponse.statusCode == 206 {
                guard Self.matchesExpectedRangeStart(httpResponse, offset: requestedResumeOffset) else {
                    try? FileManager.default.removeItem(at: partURL)
                    failAndCancel(
                        Qwen3DownloaderError.invalidHTTPResponse(filename: spec.filename),
                        completionHandler: completionHandler
                    )
                    return
                }
                try openPartFileForResume(at: requestedResumeOffset)
                receivedBytesForFile = requestedResumeOffset
                reportProgress(force: true)
                completionHandler(.allow)
            } else if httpResponse.statusCode == 200 {
                try openPartFileFromScratch()
                receivedBytesForFile = 0
                reportProgress(force: true)
                completionHandler(.allow)
            } else {
                failAndCancel(
                    Qwen3DownloaderError.httpStatus(code: httpResponse.statusCode, filename: spec.filename),
                    completionHandler: completionHandler
                )
            }
        } catch {
            failAndCancel(error, completionHandler: completionHandler)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !checkCancelled(), let fileHandle else { return }
        do {
            let nextTotal = receivedBytesForFile + Int64(data.count)
            if nextTotal > spec.expectedBytes {
                closeFileHandle()
                try? FileManager.default.removeItem(at: partURL)
                setFailureOverrideIfNeeded(Qwen3DownloaderError.oversizedResponse(filename: spec.filename))
                dataTask.cancel()
                return
            }
            try fileHandle.write(contentsOf: data)
            receivedBytesForFile = nextTotal
            reportProgress(force: false)
        } catch {
            closeFileHandle()
            setFailureOverrideIfNeeded(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        closeFileHandle()

        lock.lock()
        let cancelled = isCancelled
        let overrideError = failureOverride
        let activeContinuation = continuation
        continuation = nil
        let activeSession = self.session
        self.session = nil
        self.task = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()

        guard let activeContinuation else { return }
        if cancelled {
            activeContinuation.resume(throwing: CancellationError())
        } else if let overrideError {
            activeContinuation.resume(throwing: overrideError)
        } else if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                activeContinuation.resume(throwing: CancellationError())
            } else {
                activeContinuation.resume(throwing: error)
            }
        } else {
            activeContinuation.resume(returning: ())
        }
    }

    private func openPartFileFromScratch() throws {
        closeFileHandle()
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: partURL.path) {
            try fileManager.removeItem(at: partURL)
        }
        fileManager.createFile(atPath: partURL.path, contents: nil)
        fileHandle = try FileHandle(forWritingTo: partURL)
    }

    private func openPartFileForResume(at offset: Int64) throws {
        closeFileHandle()
        let handle = try FileHandle(forWritingTo: partURL)
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seekToEnd()
        fileHandle = handle
    }

    private func closeFileHandle() {
        guard let handle = fileHandle else { return }
        fileHandle = nil
        try? handle.close()
    }

    private func reportProgress(force: Bool) {
        guard totalBytes > 0 else { return }
        let fraction = Double(completedBytesBeforeCurrent + receivedBytesForFile) / Double(totalBytes)
        progressLimiter.report(fraction: fraction, force: force)
    }

    private func checkCancelled() -> Bool {
        lock.lock()
        let cancelled = isCancelled
        lock.unlock()
        return cancelled
    }

    private func setFailureOverrideIfNeeded(_ error: Error) {
        lock.lock()
        if failureOverride == nil {
            failureOverride = error
        }
        lock.unlock()
    }

    private func failAndCancel(
        _ error: Error,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        closeFileHandle()
        setFailureOverrideIfNeeded(error)
        completionHandler(.cancel)
    }

    private static func matchesExpectedRangeStart(_ response: HTTPURLResponse, offset: Int64) -> Bool {
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range") else {
            return true
        }
        return contentRange.lowercased().hasPrefix("bytes \(offset)-")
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
        case .insufficientDiskSpace:
            "Not enough free disk space. Need at least 1.5 GB available."
        case let .invalidHTTPResponse(filename):
            "Unexpected server response while downloading \(filename)."
        case let .httpStatus(code, filename):
            "Download failed (HTTP \(code)) for \(filename)."
        case let .oversizedResponse(filename):
            "Download size exceeded expected size for \(filename)."
        case let .incompleteTransfer(filename, _, _):
            "Download of \(filename) was interrupted. Try again to resume."
        case let .integrityMismatch(filename):
            "Downloaded file \(filename) failed integrity verification. Please try again."
        }
    }
}
