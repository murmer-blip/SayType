#if SAYTYPE_MLX
import CryptoKit
import Foundation
import os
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
    private nonisolated static let maxConcurrentDownloads = 5

    private let modelsDirectory: URL
    private let fileManager: FileManager
    private var activeTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    private(set) var state: DownloadState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((DownloadState) -> Void)?

    var modelDirectory: URL { Qwen3ModelManifest.modelDirectory(in: modelsDirectory, fileManager: fileManager) }
    var stagingDirectory: URL { Qwen3ModelManifest.stagingDirectory(in: modelsDirectory, fileManager: fileManager) }
    private(set) var isModelInstalled: Bool

    init(modelsDirectory: URL? = nil, fileManager: FileManager = .default) {
        let resolvedModelsDirectory = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        self.modelsDirectory = resolvedModelsDirectory
        self.fileManager = fileManager
        let initialModelDir = Qwen3ModelManifest.modelDirectory(in: resolvedModelsDirectory, fileManager: fileManager)
        self.isModelInstalled = Qwen3ModelManifest.isModelInstalled(at: initialModelDir, fileManager: fileManager)
    }

    isolated deinit { activeTask?.cancel() }

    @discardableResult
    func refreshModelInstalled() -> Bool {
        let installed = Qwen3ModelManifest.isModelInstalled(at: modelDirectory, fileManager: fileManager)
        isModelInstalled = installed
        return installed
    }

    func startDownload(onCompleted: @escaping () -> Void) {
        if case .downloading = state { return }
        if refreshModelInstalled() { state = .idle; onCompleted(); return }
        guard hasSufficientDiskSpace() else {
            AppLog.write("qwen3 download blocked: insufficient disk space")
            let failure = DownloadState.failed(message: UserError.diskSpace.message)
            if state == failure {
                onStateChange?(failure)
            } else {
                state = failure
            }
            return
        }

        generation &+= 1
        let currentGen = generation
        let previousTask = activeTask
        let (modelsDir, stagingDir, modelDir) = (modelsDirectory, stagingDirectory, modelDirectory)
        let stagedBytes = previousTask == nil ? Self.scanStagedBytes(in: stagingDir, fileManager: fileManager).values.reduce(0, +) : 0
        state = .downloading(fraction: min(1, max(0, Double(stagedBytes) / Double(max(Qwen3ModelManifest.totalBytes, 1)))))
        AppLog.write("qwen3 download started")

        let reportProgress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGen, case .downloading = self.state else { return }
                self.state = .downloading(fraction: fraction)
            }
        }

        activeTask = Task { [weak self] in
            await previousTask?.value
            do {
                try Task.checkCancellation()
                try await Self.runPipeline(modelsDirectory: modelsDir, onProgress: reportProgress)
                guard let self, self.generation == currentGen, !Task.isCancelled else { return }
                self.activeTask = nil
                self.refreshModelInstalled()
                self.state = .idle
                AppLog.write("qwen3 download completed directory=\(modelDir.path)")
                onCompleted()
            } catch is CancellationError {
                guard let self, self.generation == currentGen else { return }
                self.activeTask = nil
                self.state = .idle
            } catch {
                guard let self, self.generation == currentGen else { return }
                self.activeTask = nil
                self.state = .failed(message: Self.classifyAndLog(error).message)
            }
        }
    }

    func cancelDownload() {
        generation &+= 1
        let cancelGen = generation
        let previousTask = activeTask
        let stagingDir = stagingDirectory
        previousTask?.cancel()
        state = .idle

        activeTask = Task { [weak self] in
            await previousTask?.value
            let fm = self?.fileManager ?? .default
            if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
            AppLog.write("qwen3 download cancelled and staging directory removed")
            if let self, self.generation == cancelGen {
                self.activeTask = nil
            }
        }
    }

    func removeInstalledModel() throws {
        guard fileManager.fileExists(atPath: modelDirectory.path) else {
            refreshModelInstalled()
            return
        }
        try fileManager.removeItem(at: modelDirectory)
        refreshModelInstalled()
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
            let latestMod = ([entry] + children).compactMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }.max()
            guard let latestMod, latestMod < cutoff else { continue }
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
            if parent.path == candidate.path { candidate = fileManager.homeDirectoryForCurrentUser; break }
            candidate = parent
        }
        guard let available = (try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage else { return true }
        return available >= Qwen3ModelManifest.minimumFreeDiskBytes
    }

    private nonisolated static func runPipeline(modelsDirectory: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let stagingDir = Qwen3ModelManifest.stagingDirectory(in: modelsDirectory, fileManager: fm)
        let modelDir = Qwen3ModelManifest.modelDirectory(in: modelsDirectory, fileManager: fm)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        struct ProgressState {
            var completedByFile: [String: Int64]
            var lastReportTime = ContinuousClock.now - .seconds(1)
            var lastFraction: Double = -1
        }
        let progressLock = OSAllocatedUnfairLock(initialState: ProgressState(completedByFile: scanStagedBytes(in: stagingDir, fileManager: fm)))

        let report: @Sendable (String, Int64, Bool) -> Void = { filename, bytes, force in
            guard Qwen3ModelManifest.totalBytes > 0 else { return }
            let fractionToSend: Double? = progressLock.withLock { state in
                state.completedByFile[filename] = max(0, bytes)
                let fraction = min(1, max(0, Double(state.completedByFile.values.reduce(0, +)) / Double(Qwen3ModelManifest.totalBytes)))
                let now = ContinuousClock.now
                guard force || state.lastFraction < 0 || abs(fraction - state.lastFraction) >= 0.005 || state.lastReportTime.duration(to: now) >= .milliseconds(50) else { return nil }
                state.lastReportTime = now
                state.lastFraction = fraction
                return fraction
            }
            if let fractionToSend { onProgress(fractionToSend) }
        }

        let httpSession = SharedHTTPStreamSession()
        var succeeded = false
        defer {
            if succeeded {
                httpSession.finishTasksAndInvalidate()
            } else {
                httpSession.invalidateAndCancel()
            }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = Qwen3ModelManifest.files.makeIterator()
            let initialBatch = min(maxConcurrentDownloads, Qwen3ModelManifest.files.count)
            for _ in 0..<initialBatch {
                if let spec = iterator.next() {
                    group.addTask {
                        try await downloadAndVerifyFile(
                            spec: spec,
                            stagingDir: stagingDir,
                            session: httpSession,
                            report: report
                        )
                    }
                }
            }
            while try await group.next() != nil {
                if let spec = iterator.next() {
                    group.addTask {
                        try await downloadAndVerifyFile(
                            spec: spec,
                            stagingDir: stagingDir,
                            session: httpSession,
                            report: report
                        )
                    }
                }
            }
        }

        try Task.checkCancellation()
        succeeded = true
        try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: modelDir.path) { _ = try fm.replaceItemAt(modelDir, withItemAt: stagingDir) }
        else { try fm.moveItem(at: stagingDir, to: modelDir) }
    }

    private nonisolated static func downloadAndVerifyFile(
        spec: Qwen3ModelFileSpec,
        stagingDir: URL,
        session: SharedHTTPStreamSession,
        report: @escaping @Sendable (String, Int64, Bool) -> Void
    ) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let finalURL = stagingDir.appendingPathComponent(spec.filename, isDirectory: false)
        let partURL = stagingDir.appendingPathComponent("\(spec.filename).part", isDirectory: false)

        if let size = regularFileSize(at: finalURL, fileManager: fm) {
            if size == spec.expectedBytes {
                if !Task.isCancelled { try? fm.removeItem(at: partURL) }
                report(spec.filename, spec.expectedBytes, false)
                guard try verifyFile(at: finalURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                    if !Task.isCancelled { try? fm.removeItem(at: finalURL) }
                    throw TransferError.verificationFailed(spec.filename)
                }
                return
            } else if !Task.isCancelled {
                try? fm.removeItem(at: finalURL)
            }
        }

        if let size = regularFileSize(at: partURL, fileManager: fm) {
            if size == spec.expectedBytes {
                try fm.moveItem(at: partURL, to: finalURL)
                report(spec.filename, spec.expectedBytes, false)
                guard try verifyFile(at: finalURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                    if !Task.isCancelled { try? fm.removeItem(at: finalURL) }
                    throw TransferError.verificationFailed(spec.filename)
                }
                return
            } else if size > spec.expectedBytes, !Task.isCancelled {
                try? fm.removeItem(at: partURL)
            }
        }

        let url = Qwen3ModelManifest.fileURL(for: spec)
        let offset = regularFileSize(at: partURL, fileManager: fm) ?? 0
        let inlineSHA256: String?
        do {
            inlineSHA256 = try await downloadFile(
                spec: spec,
                from: url,
                to: partURL,
                resumeOffset: offset,
                session: session
            ) { report(spec.filename, $0, $1) }
        } catch TransferError.httpStatus(416, _) where offset > 0 {
            try Task.checkCancellation()
            try? fm.removeItem(at: partURL)
            report(spec.filename, 0, true)
            inlineSHA256 = try await downloadFile(
                spec: spec,
                from: url,
                to: partURL,
                resumeOffset: 0,
                session: session
            ) { report(spec.filename, $0, $1) }
        }

        try Task.checkCancellation()
        let finalSize = regularFileSize(at: partURL, fileManager: fm) ?? 0
        guard finalSize == spec.expectedBytes else {
            if finalSize > spec.expectedBytes, !Task.isCancelled { try? fm.removeItem(at: partURL) }
            throw TransferError.incomplete(spec.filename, received: finalSize, expected: spec.expectedBytes)
        }

        if let inlineSHA256 {
            guard inlineSHA256 == spec.sha256.lowercased() else {
                if !Task.isCancelled { try? fm.removeItem(at: partURL) }
                throw TransferError.verificationFailed(spec.filename)
            }
            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partURL, to: finalURL)
            report(spec.filename, spec.expectedBytes, true)
        } else {
            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partURL, to: finalURL)
            report(spec.filename, spec.expectedBytes, true)
            guard try verifyFile(at: finalURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                if !Task.isCancelled { try? fm.removeItem(at: finalURL) }
                throw TransferError.verificationFailed(spec.filename)
            }
        }
    }

    private nonisolated static func downloadFile(
        spec: Qwen3ModelFileSpec,
        from url: URL,
        to partURL: URL,
        resumeOffset: Int64,
        session: SharedHTTPStreamSession,
        onBytes: @escaping @Sendable (Int64, Bool) -> Void
    ) async throws -> String? {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if resumeOffset > 0 { request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range") }

        struct WriterState: @unchecked Sendable {
            var handle: FileHandle?
            var hasher: SHA256?
            var receivedBytes: Int64 = 0
            var closed = false
        }
        let writer = OSAllocatedUnfairLock(initialState: WriterState())
        defer {
            writer.withLock { state in
                state.closed = true
                try? state.handle?.close()
                state.handle = nil
            }
        }

        try await session.download(
            request: request,
            onResponse: { http in
                let initialBytes: Int64 = try writer.withLock { state in
                    guard !state.closed else { throw CancellationError() }
                    switch (http.statusCode, resumeOffset > 0) {
                    case (206, true):
                        let range = http.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard let range, range.hasPrefix("bytes \(resumeOffset)-") else {
                            try? FileManager.default.removeItem(at: partURL)
                            throw TransferError.invalidResponse(spec.filename, detail: "bad Content-Range")
                        }
                        let handle = try FileHandle(forWritingTo: partURL)
                        state.handle = handle
                        state.hasher = nil
                        try handle.truncate(atOffset: UInt64(resumeOffset))
                        try handle.seekToEnd()
                        state.receivedBytes = resumeOffset
                        return resumeOffset
                    case (200, _):
                        let fm = FileManager.default
                        if fm.fileExists(atPath: partURL.path) { try fm.removeItem(at: partURL) }
                        fm.createFile(atPath: partURL.path, contents: nil)
                        state.handle = try FileHandle(forWritingTo: partURL)
                        state.hasher = SHA256()
                        state.receivedBytes = 0
                        return 0
                    default:
                        throw TransferError.httpStatus(http.statusCode, spec.filename)
                    }
                }
                onBytes(initialBytes, true)
            },
            onChunk: { chunk in
                let nextTotal: Int64 = try writer.withLock { state in
                    guard !state.closed, let handle = state.handle else { throw CancellationError() }
                    let total = state.receivedBytes + Int64(chunk.count)
                    if total > spec.expectedBytes {
                        try? handle.close()
                        state.handle = nil
                        state.hasher = nil
                        try? FileManager.default.removeItem(at: partURL)
                        throw TransferError.oversized(spec.filename)
                    }
                    try handle.write(contentsOf: chunk)
                    state.hasher?.update(data: chunk)
                    state.receivedBytes = total
                    return total
                }
                onBytes(nextTotal, false)
            }
        )

        let (hasHandle, inlineDigest): (Bool, String?) = writer.withLock { state in
            let digest = state.hasher?.finalize().map { String(format: "%02x", $0) }.joined()
            return (state.handle != nil, digest)
        }
        guard hasHandle else {
            throw URLError(.badServerResponse)
        }
        return inlineDigest
    }

    private nonisolated static func verifyFile(at url: URL, expectedBytes: Int64, expectedSHA256: String) throws -> Bool {
        try Task.checkCancellation()
        guard regularFileSize(at: url, fileManager: .default) == expectedBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalRead: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let n: Int = try autoreleasepool {
                    guard let chunk = try handle.read(upToCount: verificationChunkSize), !chunk.isEmpty else { return 0 }
                    hasher.update(data: chunk)
                    return chunk.count
                }
                if n == 0 { break }
                totalRead += Int64(n)
            }
        } catch is CancellationError { throw CancellationError() } catch { return false }
        return totalRead == expectedBytes && hasher.finalize().map { String(format: "%02x", $0) }.joined() == expectedSHA256.lowercased()
    }

    private nonisolated static func scanStagedBytes(in stagingDir: URL, fileManager: FileManager) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: Qwen3ModelManifest.files.map { spec in
            if regularFileSize(at: stagingDir.appendingPathComponent(spec.filename), fileManager: fileManager) == spec.expectedBytes { return (spec.filename, spec.expectedBytes) }
            if let part = regularFileSize(at: stagingDir.appendingPathComponent("\(spec.filename).part"), fileManager: fileManager), part <= spec.expectedBytes { return (spec.filename, part) }
            return (spec.filename, 0)
        })
    }

    private nonisolated static func regularFileSize(at url: URL, fileManager: FileManager) -> Int64? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path), (attrs[.type] as? FileAttributeType) == .typeRegular, let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    private enum UserError {
        case diskSpace, network, verification
        var message: String {
            switch self {
            case .diskSpace: "Not enough free disk space. Free up at least 1.5 GB and try again."
            case .network: "Couldn’t download the Bilingual model. Check your internet connection (Hugging Face may be unavailable in some regions) and try again."
            case .verification: "The downloaded model files could not be verified. Please try again."
            }
        }
    }

    private enum TransferError: Error {
        case invalidResponse(String, detail: String), httpStatus(Int, String), oversized(String), incomplete(String, received: Int64, expected: Int64), verificationFailed(String)
    }

    private static func classifyAndLog(_ error: Error) -> UserError {
        switch error {
        case let TransferError.verificationFailed(f): AppLog.write("qwen3 download verification failed file=\(f)"); return .verification
        case let TransferError.oversized(f): AppLog.write("qwen3 download oversized file=\(f)"); return .verification
        case let TransferError.httpStatus(code, f): AppLog.write("qwen3 download HTTP \(code) file=\(f)"); return .network
        case let TransferError.invalidResponse(f, d): AppLog.write("qwen3 download invalid response file=\(f) detail=\(d)"); return .network
        case let TransferError.incomplete(f, r, e): AppLog.write("qwen3 download incomplete file=\(f) received=\(r) expected=\(e)"); return .network
        default:
            let ns = error as NSError
            AppLog.write("qwen3 download failed domain=\(ns.domain) code=\(ns.code) desc=\(error.localizedDescription)")
            return ((ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError) || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC))) ? .diskSpace : .network
        }
    }
}

/// Pipeline-scoped `URLSession` with synchronous `URLSessionDataDelegate` callbacks demultiplexed
/// by `taskIdentifier` on a single serial queue (preserves TCP backpressure and constant sub-MB RAM).
private final class SharedHTTPStreamSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class TaskEntry: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var task: URLSessionDataTask?
        let onResponse: @Sendable (HTTPURLResponse) throws -> Void
        let onChunk: @Sendable (Data) throws -> Void
        var isCancelled = false
        var isFinished = false

        init(
            onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
            onChunk: @escaping @Sendable (Data) throws -> Void
        ) {
            self.onResponse = onResponse
            self.onChunk = onChunk
        }
    }

    private struct SessionState {
        var entries: [Int: TaskEntry] = [:]
        var isInvalidated = false
    }

    private let state = OSAllocatedUnfairLock(initialState: SessionState())
    private var session: URLSession!

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 5

        let queue = OperationQueue()
        queue.name = "com.saytype.qwen3.download"
        queue.maxConcurrentOperationCount = 1

        self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    func download(
        request: URLRequest,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
        onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let dataTask = session.dataTask(with: request)
        let taskID = dataTask.taskIdentifier
        let entry = TaskEntry(onResponse: onResponse, onChunk: onChunk)
        entry.task = dataTask

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let shouldStart = state.withLock { s -> Bool in
                    if s.isInvalidated || entry.isCancelled || entry.isFinished || Task.isCancelled {
                        entry.isCancelled = true
                        entry.isFinished = true
                        entry.task = nil
                        return false
                    }
                    entry.continuation = continuation
                    s.entries[taskID] = entry
                    return true
                }
                if shouldStart {
                    dataTask.resume()
                } else {
                    dataTask.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.finish(taskID: taskID, result: .failure(CancellationError()), cancelTask: true, markCancelled: true)
        }
    }

    func finishTasksAndInvalidate() {
        session.finishTasksAndInvalidate()
    }

    func invalidateAndCancel() {
        let pending = state.withLock { s -> [(CheckedContinuation<Void, Error>?, URLSessionDataTask?)] in
            s.isInvalidated = true
            let drained = s.entries.values.compactMap { entry -> (CheckedContinuation<Void, Error>?, URLSessionDataTask?)? in
                entry.isCancelled = true
                guard !entry.isFinished else { return nil }
                entry.isFinished = true
                defer { entry.continuation = nil; entry.task = nil }
                return (entry.continuation, entry.task)
            }
            s.entries.removeAll()
            return drained
        }
        for (continuation, task) in pending {
            task?.cancel()
            continuation?.resume(throwing: CancellationError())
        }
        session.invalidateAndCancel()
    }

    private func activeEntry(for taskID: Int) -> TaskEntry? {
        state.withLock { s in
            guard let entry = s.entries[taskID], !entry.isCancelled, !entry.isFinished else { return nil }
            return entry
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let taskID = dataTask.taskIdentifier
        guard let entry = activeEntry(for: taskID) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(taskID: taskID, result: .failure(URLError(.badServerResponse)), cancelTask: true)
            return
        }
        do {
            try entry.onResponse(http)
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            finish(taskID: taskID, result: .failure(error), cancelTask: true)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        guard let entry = activeEntry(for: taskID) else { return }
        do {
            try entry.onChunk(data)
        } catch {
            dataTask.cancel()
            finish(taskID: taskID, result: .failure(error), cancelTask: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        if let error {
            let ns = error as NSError
            let mapped: Error = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) ? CancellationError() : error
            finish(taskID: taskID, result: .failure(mapped), cancelTask: false)
        } else {
            finish(taskID: taskID, result: .success(()), cancelTask: false)
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let failure = error ?? CancellationError()
        let pending = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            s.isInvalidated = true
            let drained = s.entries.values.compactMap { entry -> CheckedContinuation<Void, Error>? in
                guard !entry.isFinished else { return nil }
                entry.isFinished = true
                defer { entry.continuation = nil; entry.task = nil }
                return entry.continuation
            }
            s.entries.removeAll()
            return drained
        }
        for continuation in pending {
            continuation.resume(throwing: failure)
        }
    }

    private func finish(taskID: Int, result: Result<Void, Error>, cancelTask: Bool, markCancelled: Bool = false) {
        let (continuation, task) = state.withLock { s -> (CheckedContinuation<Void, Error>?, URLSessionDataTask?) in
            guard let entry = s.entries.removeValue(forKey: taskID) else { return (nil, nil) }
            if markCancelled { entry.isCancelled = true }
            guard !entry.isFinished else { return (nil, nil) }
            entry.isFinished = true
            defer { entry.continuation = nil; entry.task = nil }
            return (entry.continuation, entry.task)
        }
        if cancelTask { task?.cancel() }
        continuation?.resume(with: result)
    }
}
#endif
