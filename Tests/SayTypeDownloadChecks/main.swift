import CryptoKit
import Foundation
import SayTypeCore
import os

// All requests stay in-process. A stalled sibling exercises task-group cancellation.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    static let payload = Data("fixture".utf8)
    private struct Requests {
        var stalled = false
        var waitingForSibling: FixtureProtocol?
    }
    private static let requests = OSAllocatedUnfairLock(initialState: Requests())
    static var stalled: Bool { requests.withLock { $0.stalled } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // Only send the corrupt response once its sibling is in flight.
        let ready = Self.requests.withLock { state -> FixtureProtocol? in
            switch request.url?.lastPathComponent {
            case "stall":
                state.stalled = true
                defer { state.waitingForSibling = nil }
                return state.waitingForSibling
            case "bad" where !state.stalled:
                state.waitingForSibling = self
                return nil
            default:
                return self
            }
        }
        ready?.respond()
    }

    private func respond() {
        let url = request.url!
        let name = url.lastPathComponent
        let resumed = request.value(forHTTPHeaderField: "Range") == "bytes=3-"
        if name == "resume" { precondition(resumed) }
        let status = name == "retry" && resumed ? 416 : (resumed ? 206 : 200)
        let headers = status == 206 ? ["Content-Range": "bytes 3-6/7"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status != 416 {
            let bytes = name == "bad" ? Data("invalid".utf8) : Self.payload
            client?.urlProtocol(self, didLoad: bytes.dropFirst(resumed ? 3 : 0))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.lastPathComponent == "stall" { Self.requests.withLock { $0.stalled = false } }
    }
}

@main
struct SayTypeDownloadChecks {
    static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            fatalError("Download checks timed out")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let staging = Qwen3ModelManifest.stagingDirectory(in: root)
        let installed = Qwen3ModelManifest.modelDirectory(in: root)
        let bytes = FixtureProtocol.payload
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]

        @Sendable func run(_ names: [String], progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
            let files = names.map { Qwen3ModelFileSpec(filename: $0, expectedBytes: Int64(bytes.count), sha256: digest) }
            try await Qwen3ModelDownloader.runPipeline(
                modelsDirectory: root, files: files, configuration: config, onProgress: progress
            )
        }

        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for name in ["resume", "retry"] {
            try bytes.prefix(3).write(to: staging.appendingPathComponent(name + ".part"))
        }
        try await run(["fresh", "resume", "retry"])
        for name in ["fresh", "resume", "retry"] {
            let actual = try Data(contentsOf: installed.appendingPathComponent(name))
            precondition(actual == bytes)
        }
        try fm.removeItem(at: installed)

        // Invalidate a completed file after its hash passes but before promotion.
        for change in ["delete", "replace", "rewrite"] {
            let changed = OSAllocatedUnfairLock(initialState: false)
            let url = staging.appendingPathComponent("config.json")
            do {
                try await run(["config.json"]) { _ in
                    guard FileManager.default.fileExists(atPath: url.path) else { return }
                    switch change {
                    case "delete":
                        try! FileManager.default.removeItem(at: url)
                    case "replace":
                        try! Data("invalid".utf8).write(to: url, options: .atomic)
                    default: // Same file and size, so only the modification time gives it away.
                        let handle = try! FileHandle(forWritingTo: url)
                        try! handle.write(contentsOf: Data("invalid".utf8))
                        try! handle.close()
                    }
                    changed.withLock { $0 = true }
                }
                preconditionFailure("Promoted altered staging directory")
            } catch {
                precondition(changed.withLock { $0 } && !fm.fileExists(atPath: installed.path))
            }
            try fm.removeItem(at: staging)
        }

        // The received bytes can match the manifest even when the bytes on disk do not.
        let overwritten = OSAllocatedUnfairLock(initialState: false)
        let part = staging.appendingPathComponent("overwrite.part")
        do {
            try await run(["overwrite"]) { fraction in
                guard fraction == 1, FileManager.default.fileExists(atPath: part.path) else { return }
                let handle = try! FileHandle(forWritingTo: part)
                try! handle.write(contentsOf: Data([0]))
                try! handle.close()
                overwritten.withLock { $0 = true }
            }
            preconditionFailure("Promoted modified partial file")
        } catch {
            precondition(overwritten.withLock { $0 } && !fm.fileExists(atPath: installed.path))
        }

        let stalled = Task { try await run(["stall"]) }
        while !FixtureProtocol.stalled {
            try await Task.sleep(for: .milliseconds(5))
        }
        stalled.cancel()
        do {
            try await stalled.value
            preconditionFailure("Cancelled transfer completed")
        } catch is CancellationError {}
        while FixtureProtocol.stalled {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(!fm.fileExists(atPath: installed.path))

        do {
            try await run(["stall", "bad"])
            preconditionFailure("Invalid checksum accepted")
        } catch {
            precondition(!fm.fileExists(atPath: installed.path))
        }
        while FixtureProtocol.stalled {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await run(["fresh"])
        precondition(fm.fileExists(atPath: installed.path))
        print("SayTypeDownloadChecks: fresh, resume, 416, staging changes, cancellation, checksum failure and retry passed")
    }
}
