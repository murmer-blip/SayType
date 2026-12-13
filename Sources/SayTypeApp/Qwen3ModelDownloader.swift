#if SAYTYPE_MLX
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
    private let fileManager: FileManager
    private var activeTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    private(set) var state: DownloadState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((DownloadState) -> Void)?

    var modelDirectory: URL { Qwen3ModelManifest.modelDirectory(in: modelsDirectory, fileManager: fileManager) }
    var stagingDirectory: URL { Qwen3ModelManifest.stagingDirectory(in: modelsDirectory, fileManager: fileManager) }
    var isModelInstalled: Bool { Qwen3ModelManifest.isModelInstalled(at: modelDirectory, fileManager: fileManager) }

    init(modelsDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.modelsDirectory = modelsDirectory ?? Qwen3ModelManifest.defaultModelsDirectory(fileManager: fileManager)
        self.fileManager = fileManager
    }

    isolated deinit { activeTask?.cancel() }

    func startDownload(onCompleted: @escaping () -> Void) {
        if case .downloading = state { return }
        if isModelInstalled { state = .idle; onCompleted(); return }
        guard hasSufficientDiskSpace() else {
            AppLog.write("qwen3 download blocked: insufficient disk space")
            state = .failed(message: UserError.diskSpace.message)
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
        let previousTask = activeTask
        let stagingDir = stagingDirectory
        previousTask?.cancel()
        state = .idle

        activeTask = Task { [weak self] in
            await previousTask?.value
            let fm = self?.fileManager ?? .default
            if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
            AppLog.write("qwen3 download cancelled and staging directory removed")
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

        var completedByFile = scanStagedBytes(in: stagingDir, fileManager: fm)
        var lastReportTime = ContinuousClock.now - .seconds(1)
        var lastFraction: Double = -1

        func report(_ filename: String, bytes: Int64, force: Bool = false) {
            guard Qwen3ModelManifest.totalBytes > 0 else { return }
            completedByFile[filename] = max(0, bytes)
            let fraction = min(1, max(0, Double(completedByFile.values.reduce(0, +)) / Double(Qwen3ModelManifest.totalBytes)))
            let now = ContinuousClock.now
            guard force || lastFraction < 0 || abs(fraction - lastFraction) >= 0.005 || lastReportTime.duration(to: now) >= .milliseconds(50) else { return }
            lastReportTime = now
            lastFraction = fraction
            onProgress(fraction)
        }

        for spec in Qwen3ModelManifest.files {
            try Task.checkCancellation()
            let finalURL = stagingDir.appendingPathComponent(spec.filename, isDirectory: false)
            let partURL = stagingDir.appendingPathComponent("\(spec.filename).part", isDirectory: false)

            if let size = regularFileSize(at: finalURL, fileManager: fm) {
                if size == spec.expectedBytes {
                    if !Task.isCancelled { try? fm.removeItem(at: partURL) }
                    report(spec.filename, bytes: spec.expectedBytes)
                    continue
                } else if !Task.isCancelled { try? fm.removeItem(at: finalURL) }
            }
            if let size = regularFileSize(at: partURL, fileManager: fm) {
                if size == spec.expectedBytes {
                    try fm.moveItem(at: partURL, to: finalURL)
                    report(spec.filename, bytes: spec.expectedBytes)
                    continue
                } else if size > spec.expectedBytes, !Task.isCancelled { try? fm.removeItem(at: partURL) }
            }

            let url = Qwen3ModelManifest.fileURL(for: spec)
            let offset = regularFileSize(at: partURL, fileManager: fm) ?? 0
            do {
                try await downloadFile(spec: spec, from: url, to: partURL, resumeOffset: offset) { report(spec.filename, bytes: $0, force: $1) }
            } catch TransferError.httpStatus(416, _) where offset > 0 {
                try Task.checkCancellation()
                try? fm.removeItem(at: partURL)
                report(spec.filename, bytes: 0, force: true)
                try await downloadFile(spec: spec, from: url, to: partURL, resumeOffset: 0) { report(spec.filename, bytes: $0, force: $1) }
            }

            try Task.checkCancellation()
            let finalSize = regularFileSize(at: partURL, fileManager: fm) ?? 0
            guard finalSize == spec.expectedBytes else {
                if finalSize > spec.expectedBytes, !Task.isCancelled { try? fm.removeItem(at: partURL) }
                throw TransferError.incomplete(spec.filename, received: finalSize, expected: spec.expectedBytes)
            }
            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partURL, to: finalURL)
            report(spec.filename, bytes: spec.expectedBytes, force: true)
        }

        // Verify exact byte size and streaming SHA256 for all files before atomic promotion.
        for spec in Qwen3ModelManifest.files {
            try Task.checkCancellation()
            let stagedURL = stagingDir.appendingPathComponent(spec.filename, isDirectory: false)
            guard try verifyFile(at: stagedURL, expectedBytes: spec.expectedBytes, expectedSHA256: spec.sha256) else {
                if !Task.isCancelled { try? fm.removeItem(at: stagedURL) }
                throw TransferError.verificationFailed(spec.filename)
            }
        }

        try Task.checkCancellation()
        try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: modelDir.path) { _ = try fm.replaceItemAt(modelDir, withItemAt: stagingDir) }
        else { try fm.moveItem(at: stagingDir, to: modelDir) }
    }

    private nonisolated static func downloadFile(
        spec: Qwen3ModelFileSpec, from url: URL, to partURL: URL, resumeOffset: Int64, onBytes: (Int64, Bool) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if resumeOffset > 0 { request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range") }

        let (http, chunks, cancelStream) = try await HTTPChunkStream.open(request: request)
        defer { cancelStream() }

        let handle: FileHandle
        var receivedBytes: Int64
        switch (http.statusCode, resumeOffset > 0) {
        case (206, true):
            let range = http.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let range, range.hasPrefix("bytes \(resumeOffset)-") else {
                if !Task.isCancelled { try? FileManager.default.removeItem(at: partURL) }
                throw TransferError.invalidResponse(spec.filename, detail: "bad Content-Range")
            }
            handle = try FileHandle(forWritingTo: partURL)
            try handle.truncate(atOffset: UInt64(resumeOffset))
            try handle.seekToEnd()
            receivedBytes = resumeOffset
        case (200, _):
            let fm = FileManager.default
            if fm.fileExists(atPath: partURL.path) { try fm.removeItem(at: partURL) }
            fm.createFile(atPath: partURL.path, contents: nil)
            handle = try FileHandle(forWritingTo: partURL)
            receivedBytes = 0
        default:
            throw TransferError.httpStatus(http.statusCode, spec.filename)
        }
        defer { try? handle.close() }
        onBytes(receivedBytes, true)

        for try await chunk in chunks {
            try Task.checkCancellation()
            let nextTotal = receivedBytes + Int64(chunk.count)
            if nextTotal > spec.expectedBytes {
                try? handle.close()
                if !Task.isCancelled { try? FileManager.default.removeItem(at: partURL) }
                throw TransferError.oversized(spec.filename)
            }
            try handle.write(contentsOf: chunk)
            receivedBytes = nextTotal
            onBytes(receivedBytes, false)
        }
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

/// Wire-speed chunked async byte stream over `URLSessionDataDelegate` (avoids byte-by-byte `URLSession.AsyncBytes` overhead on 708 MB downloads).
private final class HTTPChunkStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let streamContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?

    private init(_ streamContinuation: AsyncThrowingStream<Data, Error>.Continuation) { self.streamContinuation = streamContinuation }

    static func open(request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>, @Sendable () -> Void) {
        var cont: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { cont = $0 }
        let delegate = HTTPChunkStream(cont!)

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600

        let queue = OperationQueue()
        queue.name = "com.saytype.qwen3.download"
        queue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        let dataTask = session.dataTask(with: request)
        let cancel: @Sendable () -> Void = { dataTask.cancel(); session.invalidateAndCancel() }
        cont?.onTermination = { _ in cancel() }

        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<HTTPURLResponse, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()); cancel(); return }
                delegate.responseContinuation = c
                dataTask.resume()
            }
        } onCancel: { cancel() }
        return (response, stream, cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            responseContinuation?.resume(throwing: URLError(.badServerResponse))
            responseContinuation = nil
            completionHandler(.cancel)
            return
        }
        responseContinuation?.resume(returning: http)
        responseContinuation = nil
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { streamContinuation.yield(data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish(error: error, invalidate: session) }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) { finish(error: error ?? CancellationError(), invalidate: nil) }

    private func finish(error: Error?, invalidate session: URLSession?) {
        let resolved: Error? = error.map { ($0 as NSError).domain == NSURLErrorDomain && ($0 as NSError).code == NSURLErrorCancelled ? CancellationError() : $0 }
        if let pending = responseContinuation { responseContinuation = nil; pending.resume(throwing: resolved ?? URLError(.badServerResponse)) }
        streamContinuation.finish(throwing: resolved)
        session?.finishTasksAndInvalidate()
    }
}
#endif
