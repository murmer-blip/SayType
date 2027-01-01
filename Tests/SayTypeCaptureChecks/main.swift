import AppKit
@preconcurrency import AVFoundation
import Foundation
import SayTypeCore

/// Drives the real `DictationCoordinator` with a fake engine and a private pasteboard.
/// `scripts/test.sh` then checks that the transcript below never reached `SayType.log`.
@main
struct SayTypeCaptureChecks {
    static let transcript = "transcript-canary"

    struct EngineFailure: LocalizedError { var errorDescription: String? { "engine failed" } }

    @MainActor
    final class FakeEngine: DictationEngine {
        let requiresSpeechAuthorization = false
        var currentText: String { transcript }
        /// What the recorder would return: taken from a real `SampleAccumulator`.
        let samples: [Float]
        var transcript = SayTypeCaptureChecks.transcript
        var failsToStart = false
        var failsToStop = false
        var onError: ((Error) -> Void)?
        /// Outlives `trace` only if something leaks it.
        weak var lastTrace: DictationSessionTrace?
        private(set) var trace: DictationSessionTrace?

        init(sampleCount: Int) {
            let accumulator = SampleAccumulator(initialCapacity: sampleCount, maximumSampleCount: sampleCount)
            [Float](repeating: 0.1, count: sampleCount).withUnsafeBufferPointer(accumulator.append)
            samples = accumulator.takeAllSamples()
        }

        func start(
            trace: DictationSessionTrace?, partial: @escaping (String) -> Void, onError: @escaping (Error) -> Void
        ) async throws {
            await cancel()
            self.trace = trace
            lastTrace = trace
            self.onError = onError
            trace?.microphone = AudioInputCandidate(id: 1, name: "Test Microphone", inputChannelCount: 1, transport: .virtual)
            if failsToStart { throw EngineFailure() }
        }

        func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
            let trace = self.trace
            self.trace = nil
            trace?.samples = samples
            await Task.yield()
            if failsToStop { throw EngineFailure() }
            trace?.rawTranscript = transcript
            trace?.processedTranscript = transcript
            return transcript
        }

        func cancel() async { trace = nil }
    }

    @MainActor
    final class Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-capture-\(UUID().uuidString)", isDirectory: true)
        let directory: URL
        let engine: FakeEngine
        private(set) var storeCount = 0
        var pasteFails = false
        private let board = NSPasteboard.withUniqueName()
        private let suite: String
        private let defaults: UserDefaults
        private var store: DebugSessionStore?
        private var state = SayTypeState.idle
        private var pastedAt: ContinuousClock.Instant?
        private var seen: Set<String> = []
        private var coordinator: DictationCoordinator!

        init(sampleCount: Int, limits: DebugSessionStore.Limits = .init()) {
            directory = root.appendingPathComponent("sessions", isDirectory: true)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // A suite named by path keeps its plist out of the user's Preferences folder.
            suite = root.appendingPathComponent("defaults").path
            defaults = UserDefaults(suiteName: suite)!
            DictationModePreferences.set(.bilingual, in: defaults)
            engine = FakeEngine(sampleCount: sampleCount)
            coordinator = DictationCoordinator(
                bilingualService: engine,
                isBilingualModelInstalled: { true },
                defaults: defaults,
                pasteService: PasteService(
                    pasteboard: board,
                    isAccessibilityTrusted: { true },
                    sendPaste: { [unowned self] in
                        if pasteFails { throw EngineFailure() }
                        pastedAt = .now
                    },
                    waitBeforePaste: {},
                    restoreDelay: .zero
                ),
                requestMicrophoneAccess: {},
                makeDebugStore: { [unowned self] in
                    storeCount += 1
                    let store = DebugSessionStore(directory: directory, limits: limits, log: { AppLog.write($0) })
                    self.store = store
                    return store
                },
                stateChanged: { [unowned self] in state = $0 }
            )
            SayTypeCaptureChecks.cleanup = { [root, board] in
                try? FileManager.default.removeItem(at: root)
                board.releaseGlobally()
            }
        }

        func finish() {
            defaults.removePersistentDomain(forName: suite)
            SayTypeCaptureChecks.cleanup()
            SayTypeCaptureChecks.cleanup = {}
        }

        func set(sessions: Bool, audio: Bool) {
            defaults.set(sessions, forKey: DebugCaptureOptions.sessionsKey)
            defaults.set(audio, forKey: DebugCaptureOptions.audioKey)
        }

        private func wait(_ done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(10)
            while !done() {
                SayTypeCaptureChecks.expect(ContinuousClock.now < deadline, "timed out waiting for the coordinator")
                await Task.yield()
            }
        }

        private var isRecording: Bool { if case .recording = state { true } else { false } }
        private var isSettled: Bool { switch state { case .finished, .failed: true; default: false } }

        func start() async {
            state = .idle
            coordinator.toggle()
            await wait { isRecording || isSettled }
        }

        /// Milliseconds from the stop request to the synthetic Command-V, or nil if nothing was pasted.
        @discardableResult
        func stop() async -> Double? {
            pastedAt = nil
            let begin = ContinuousClock.now
            coordinator.toggle()
            await wait { isSettled }
            return pastedAt.map { ($0 - begin) / .milliseconds(1) }
        }

        func interrupt() async {
            engine.onError?(EngineFailure())
            await wait { isSettled }
        }

        func drain() { store?.flush() }

        /// Files that appeared since the last call, as (json, wav).
        func newFiles() -> (json: [String], wav: [String]) {
            drain()
            let names = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            let added = names.subtracting(seen)
            seen.formUnion(names)
            return (added.filter { $0.hasSuffix(".json") }, added.filter { $0.hasSuffix(".wav") })
        }

        func record(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
    }

    /// `exit` skips `defer`, and the 10-minute captures are large.
    @MainActor static var cleanup: () -> Void = {}

    @MainActor
    static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard !condition else { return }
        fputs("Capture check failed at line \(line): \(message)\n", stderr)
        cleanup()
        exit(1)
    }

    @MainActor
    static func main() async throws {
        // AppLog writes to the home directory, so never run against the real one.
        let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        expect(!home.isEmpty && AppLog.url.path.hasPrefix(home), "set CFFIXED_USER_HOME to a scratch directory")

        try await checkSwitchesOff()
        try await checkSwitchCombinations()
        try await checkOutcomes()
        await checkSampleSharing()
        await checkModalAlertGate()
        checkDebugAudioTap()
        checkStreamingBuffer()
        await checkStopToPasteLatency()
        AppLog.flush()
        print("SayTypeCaptureChecks: all checks passed")
    }

    /// P8: with both switches off nothing capture-related exists, but the latency is still logged.
    @MainActor
    static func checkSwitchesOff() async throws {
        let h = Harness(sampleCount: 16_000)
        defer { h.finish() }
        await h.start()
        expect(h.engine.trace == nil, "off state created a trace")
        expect(await h.stop() != nil, "off state did not paste")
        h.engine.failsToStop = true
        await h.start(); await h.stop()
        h.engine.failsToStop = false
        await h.start(); await h.interrupt()
        h.engine.failsToStart = true
        await h.start()
        expect(h.storeCount == 0, "off state created a store")
        expect(!FileManager.default.fileExists(atPath: h.directory.path), "off state created a directory")

        AppLog.flush()
        let log = try String(contentsOf: AppLog.url, encoding: .utf8)
        expect(
            log.contains(#/paste posted chars=17 stopToPasteMs=[0-9]+\n/#), "stopToPasteMs was not logged while off"
        )
        expect(!log.contains("debug capture"), "off state logged capture activity")
        print("P8 off state: no trace, no store, no directory")
    }

    /// Each switch controls exactly its own file type and applies to the next dictation.
    @MainActor
    static func checkSwitchCombinations() async throws {
        let h = Harness(sampleCount: 16_000)
        defer { h.finish() }

        func dictate(sessions: Bool, audio: Bool) async -> (json: [String], wav: [String]) {
            h.set(sessions: sessions, audio: audio)
            await h.start()
            // Flipping the switches halfway must not change a dictation that is already running.
            h.set(sessions: !sessions, audio: !audio)
            await h.stop()
            return h.newFiles()
        }

        var files = await dictate(sessions: false, audio: false)
        expect(files.json.isEmpty && files.wav.isEmpty && h.storeCount == 0, "off/off wrote a capture")

        files = await dictate(sessions: false, audio: true)
        expect(files.json.isEmpty && files.wav.count == 1, "off/on must write only a WAV")

        files = await dictate(sessions: true, audio: false)
        expect(files.json.count == 1 && files.wav.isEmpty, "on/off must write only JSON")
        var record = try h.record(files.json[0])
        expectPasted(record)
        var audio = record["audio"] as? [String: Any]
        expect(audio?["sampleCount"] as? Int == 16_000 && audio?["rms"] is Double, "on/off lost the audio stats")
        expect(audio?["file"] == nil, "on/off named a WAV that does not exist")

        files = await dictate(sessions: true, audio: true)
        expect(files.json.count == 1 && files.wav.count == 1, "on/on must write both files")
        record = try h.record(files.json[0])
        expectPasted(record)
        audio = record["audio"] as? [String: Any]
        expect(audio?["file"] as? String == files.wav[0], "on/on JSON does not name its WAV")
        expect(files.json[0].dropLast(5) == files.wav[0].dropLast(4), "on/on file stems differ")

        expect(h.storeCount == 1, "the store must be created once")
    }

    @MainActor
    static func expectPasted(_ record: [String: Any], line: UInt = #line) {
        expect(record["outcome"] as? String == "pasted", "wrong outcome", line: line)
        expect((record["stopToPasteMs"] as? Double ?? -1) > 0, "pasted record lacks stopToPasteMs", line: line)
        expect(record["rawTranscript"] as? String == transcript, "wrong raw transcript", line: line)
        expect(record["processedTranscript"] as? String == transcript, "wrong processed transcript", line: line)
        // The coordinator reads the real Caps Lock state.
        let pasted = TranscriptCapitalization.applyingCapsLock(to: transcript, enabled: record["capsLock"] as! Bool)
        expect(record["pastedText"] as? String == pasted, "wrong pasted text", line: line)
        expect(record["failureReason"] == nil, "pasted record has a failure reason", line: line)
        let microphone = record["microphone"] as? [String: Any]
        expect(microphone?["name"] as? String == "Test Microphone", "missing microphone", line: line)
    }

    @MainActor
    static func checkOutcomes() async throws {
        let h = Harness(sampleCount: 16_000)
        defer { h.finish() }
        h.set(sessions: true, audio: true)

        /// Every dictation must produce one JSON, and a WAV exactly when audio was still available.
        func next(_ outcome: String, failed: Bool, hasAudio: Bool, line: UInt = #line) throws -> [String: Any] {
            let files = h.newFiles()
            expect(files.json.count == 1, "\(outcome) must write one JSON", line: line)
            expect(files.wav.count == (hasAudio ? 1 : 0), "\(outcome) wrote the wrong number of WAVs", line: line)
            let record = try h.record(files.json[0])
            expect(record["outcome"] as? String == outcome, "expected outcome \(outcome)", line: line)
            expect(record["failureReason"] as? String == (failed ? "engine failed" : nil), "\(outcome) reason", line: line)
            expect((record["audio"] != nil) == hasAudio, "\(outcome) audio stats", line: line)
            expect(record["microphone"] != nil, "\(outcome) lost the microphone", line: line)
            if outcome != "pasted" {
                expect(record["pastedText"] == nil && record["stopToPasteMs"] == nil, "\(outcome) claims a paste", line: line)
            }
            expect(h.engine.lastTrace == nil, "\(outcome) leaked its trace", line: line)
            return record
        }

        await h.start(); await h.stop()
        expectPasted(try next("pasted", failed: false, hasAudio: true))

        h.engine.transcript = ""
        await h.start(); await h.stop()
        var record = try next("empty", failed: false, hasAudio: true)
        expect(record["rawTranscript"] as? String == "", "empty lost its raw transcript")
        h.engine.transcript = transcript

        h.engine.failsToStop = true
        await h.start(); await h.stop()
        record = try next("transcription_failed", failed: true, hasAudio: true)
        expect(record["rawTranscript"] == nil, "transcription_failed has a transcript")
        h.engine.failsToStop = false

        h.pasteFails = true
        await h.start(); await h.stop()
        record = try next("paste_failed", failed: true, hasAudio: true)
        expect(record["processedTranscript"] as? String == transcript, "paste_failed lost its transcript")
        h.pasteFails = false

        await h.start(); await h.interrupt()
        await Task.yield() // The engine is cancelled in its own task.
        _ = try next("interrupted", failed: true, hasAudio: false)

        h.engine.failsToStart = true
        await h.start()
        _ = try next("start_failed", failed: true, hasAudio: false)
        h.engine.failsToStart = false

        // A failure must not leave anything behind for the next dictation.
        await h.start(); await h.stop()
        expectPasted(try next("pasted", failed: false, hasAudio: true))
        expect(h.storeCount == 1, "the store must be created once")
    }

    /// The submitted array must be the recorder's own buffer; a copy would cost up to 38 MB on the main actor.
    @MainActor
    static func checkSampleSharing() async {
        let h = Harness(sampleCount: 16_000)
        defer { h.finish() }
        h.set(sessions: true, audio: true)
        await h.start()
        let trace = h.engine.trace
        await h.stop()
        h.drain()
        let recorded = h.engine.samples.withUnsafeBufferPointer(\.baseAddress)
        let submitted = trace?.makeCapture(outcome: .pasted).samples.withUnsafeBufferPointer(\.baseAddress)
        expect(recorded != nil && submitted == recorded, "captured samples were copied")
    }

    /// A modal alert blocks the main queue, so it must never open during a paste or its clipboard restore.
    @MainActor
    static func checkModalAlertGate() async {
        let board = NSPasteboard.withUniqueName()
        let suite = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-alert-\(UUID().uuidString)").path
        let defaults = UserDefaults(suiteName: suite)!
        cleanup = {
            board.releaseGlobally()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defer { cleanup(); cleanup = {} }
        DictationModePreferences.set(.bilingual, in: defaults)
        board.clearContents()
        board.setString("Original", forType: .string)

        var state = SayTypeState.idle
        var readyDuringPaste: Bool?
        weak var current: DictationCoordinator?
        let coordinator = DictationCoordinator(
            bilingualService: FakeEngine(sampleCount: 16),
            isBilingualModelInstalled: { true },
            defaults: defaults,
            pasteService: PasteService(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: {
                    // A failed hotkey registration retry can publish a failure at any moment.
                    current?.setFailure("Hotkey unavailable")
                    readyDuringPaste = await current?.readyForModalAlert()
                },
                waitBeforePaste: {},
                restoreDelay: .milliseconds(100)
            ),
            requestMicrophoneAccess: {},
            stateChanged: { state = $0 }
        )
        current = coordinator
        func wait(_ done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(10)
            while !done() {
                expect(ContinuousClock.now < deadline, "timed out waiting for the alert check")
                await Task.yield()
            }
        }
        func startRecording() async {
            coordinator.toggle()
            await wait { if case .recording = state { true } else { false } }
        }
        func stopRecording() async {
            coordinator.toggle()
            await wait { if case .finished = state { true } else { false } }
        }

        expect(await coordinator.readyForModalAlert(), "an idle app must show alerts immediately")
        await startRecording()
        expect(await !coordinator.readyForModalAlert(), "an alert may interrupt a recording")
        await stopRecording()
        expect(readyDuringPaste == false, "an alert may interrupt the paste keystrokes")
        expect(board.string(forType: .string) != "Original", "the clipboard was restored too early")
        expect(await coordinator.readyForModalAlert(), "an alert was lost after the paste")
        expect(board.string(forType: .string) == "Original", "an alert may open before the clipboard is restored")

        // A dictation that starts while an alert waits for the clipboard keeps the alert deferred.
        await startRecording()
        await stopRecording()
        var ready: Bool?
        let waiting = Task { @MainActor in ready = await coordinator.readyForModalAlert() }
        await startRecording()
        expect(ready == nil, "the alert did not wait for the clipboard")
        await waiting.value
        expect(ready == false, "an alert may interrupt a new recording")
        await stopRecording()
        expect(await coordinator.readyForModalAlert(), "the alert stayed blocked after the last paste")
        print("Modal alerts wait for recording, paste and clipboard restore")
    }

    /// Apple mode's extra tap: resamples to 16 kHz mono, hands its samples over once, and is released.
    @MainActor
    static func checkDebugAudioTap() {
        weak var released: DebugAudioTap?
        for (sampleRate, channels) in [(48_000.0, 1), (44_100.0, 2), (16_000.0, 1)] {
            autoreleasepool {
                let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))!
                guard let tap = DebugAudioTap(inputFormat: format) else {
                    return expect(false, "no tap for \(sampleRate) Hz, \(channels) channels")
                }
                released = tap
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
                tap.receive(buffer) // Empty buffers are ignored.
                buffer.frameLength = 1024
                for channel in 0..<channels {
                    for frame in 0..<1024 { buffer.floatChannelData![channel][frame] = 0.25 }
                }
                let buffers = Int(sampleRate) / 1024
                for _ in 0..<buffers { tap.receive(buffer) }

                let samples = tap.takeAllSamples()
                let expected = Double(buffers * 1024) * 16_000 / sampleRate
                expect(abs(Double(samples.count) - expected) < 64, "tap returned \(samples.count) samples at \(sampleRate) Hz")
                expect(abs(samples[samples.count / 2] - 0.25) < 0.01, "tap changed the signal level")
                expect(tap.takeAllSamples().isEmpty, "tap returned its samples twice")
            }
            expect(released == nil, "tap leaked")
        }
    }

    /// Cursor reads, discards and the cap on audio that was not decoded yet.
    @MainActor
    static func checkStreamingBuffer() {
        func write(_ count: Int, from start: Int, to buffer: SampleAccumulator) -> Range<Int64> {
            (0..<count).map { Float(start + $0) }.withUnsafeBufferPointer(buffer.appendReportingRange)
        }
        let small = SampleAccumulator(uncommittedSampleCap: 10)
        expect(write(8, from: 0, to: small) == 0..<8, "wrong first range")
        expect(small.readRange(startSample: 2, endSample: 5) == [2, 3, 4], "wrong samples")
        expect(write(4, from: 8, to: small) == 8..<10, "the cap must shorten the range")
        expect(write(1, from: 0, to: small).isEmpty, "a full buffer must store nothing")
        small.discard(upToSample: 6)
        expect(small.oldestAvailableSample == 6 && small.totalSamplesWritten == 10, "wrong positions")
        expect(small.readRange(startSample: 0, endSample: 99) == [6, 7, 8, 9], "reads must be clamped")
        small.discard(upToSample: 3)
        expect(small.oldestAvailableSample == 6, "discard moved backwards")
        expect(write(6, from: 10, to: small) == 10..<16, "discarding must free room under the cap")
        small.discard(upToSample: .max)
        expect(small.oldestAvailableSample == 16 && small.takeAllSamples().isEmpty, "discard past the end")

        // One hour, 100 ms at a time, keeping the last 12 s.
        let long = SampleAccumulator(uncommittedSampleCap: 960_000)
        let chunk = [Float](repeating: 0.1, count: 1_600)
        var largest = 0
        for _ in 0..<36_000 {
            chunk.withUnsafeBufferPointer(long.append)
            long.discard(upToSample: long.totalSamplesWritten - 192_000)
            largest = max(largest, long.storedSampleCount)
        }
        expect(long.totalSamplesWritten == 57_600_000, "an hour lost samples")
        expect(largest <= 400_000, "an hour of live typing held \(largest) samples")
        // Positions must still find the right samples after the storage was compacted.
        let tail = write(4, from: 1, to: long)
        expect(tail == 57_600_000..<57_600_004, "compaction moved the next position")
        expect(
            long.readRange(startSample: tail.lowerBound - 1, endSample: tail.upperBound) == [0.1, 1, 2, 3, 4],
            "compaction moved samples"
        )
        expect(long.takeAllSamples().count == 192_004, "compaction lost undiscarded samples")
        print("P9 one hour of live audio: at most \(largest) samples in memory")
    }

    /// P7: capture off and on interleaved with a 10-minute recording, the longest the recorder allows.
    @MainActor
    static func checkStopToPasteLatency() async {
        let h = Harness(sampleCount: 9_600_000, limits: .init(sessions: 2, audioClips: 1))
        defer { h.finish() }
        let warmup = 4, rounds = 60
        var off: [Double] = [], on: [Double] = []
        for round in 0..<(warmup + rounds) {
            let enabled = round % 2 == 1
            h.set(sessions: enabled, audio: enabled)
            await h.start()
            expect((h.engine.trace != nil) == enabled, "P7 ran with the wrong switches")
            guard let elapsed = await h.stop() else { return expect(false, "P7 round did not paste") }
            h.drain() // Keep rounds independent of the background writer.
            guard round >= warmup else { continue }
            if enabled { on.append(elapsed) } else { off.append(elapsed) }
        }
        expect(off.count == 30 && on.count == 30, "P7 needs 30 rounds each")
        off.sort(); on.sort()
        func p95(_ sorted: [Double]) -> Double { sorted[sorted.count * 95 / 100] }
        func median(_ sorted: [Double]) -> Double { (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2 }
        let medianDelta = median(on) - median(off)
        let p95Delta = p95(on) - p95(off)
        print(String(
            format: "P7 stop-to-paste, 9.6M samples, 30 each: off median %.3f ms p95 %.3f ms, on median %.3f ms p95 %.3f ms",
            median(off), p95(off), median(on), p95(on)
        ))
        print(String(
            format: "P7 added by capture: median %+.3f ms (budget 2), p95 %+.3f ms (budget 10)", medianDelta, p95Delta
        ))
        expect(medianDelta <= 2, "P7 median exceeded its budget")
        expect(p95Delta <= 10, "P7 p95 exceeded its budget")
    }
}
