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

    /// Suspends chosen calls until the check releases them, oldest first.
    @MainActor
    final class Gate {
        var holds = 0
        private var waiting: [CheckedContinuation<Void, any Error>] = []
        var held: Int { waiting.count }

        func pass() async throws {
            guard holds > 0 else { return }
            holds -= 1
            try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func release(throwing error: (any Error)? = nil) {
            let call = waiting.removeFirst()
            if let error { call.resume(throwing: error) } else { call.resume() }
        }
    }

    /// A held `start` or `stop` finishes normally even after a newer one began, which is the worst
    /// case for the coordinator.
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
        var onCommit: ((String) -> Void)?
        var onAudioLevel: (@MainActor @Sendable (Float) -> Void)?
        private(set) var deliveryMode: DictationDeliveryMode?
        /// Committed during `stop`, before the tail is returned.
        var commitsWhileStopping: [String] = []
        /// Outlives `trace` only if something leaks it.
        weak var lastTrace: DictationSessionTrace?
        private(set) var trace: DictationSessionTrace?
        let startGate = Gate(), stopGate = Gate(), cancelGate = Gate()
        private(set) var startCount = 0
        /// Calls from the coordinator only.
        private(set) var cancelCount = 0
        private(set) var onLoadingModel: ((Bool) -> Void)?

        init(sampleCount: Int) {
            let accumulator = SampleAccumulator(initialCapacity: sampleCount, maximumSampleCount: sampleCount)
            [Float](repeating: 0.1, count: sampleCount).withUnsafeBufferPointer(accumulator.append)
            samples = accumulator.takeAllSamples()
        }

        func start(
            deliveryMode: DictationDeliveryMode,
            trace: DictationSessionTrace?,
            onCommit: @escaping (String) -> Void,
            partial: @escaping (String) -> Void,
            onAudioLevel: @escaping @MainActor @Sendable (Float) -> Void,
            onError: @escaping (Error) -> Void
        ) async throws {
            startCount += 1
            self.deliveryMode = deliveryMode
            self.onCommit = onCommit
            self.onAudioLevel = onAudioLevel
            self.trace = trace
            lastTrace = trace
            self.onError = onError
            trace?.microphone = AudioInputCandidate(id: 1, name: "Test Microphone", inputChannelCount: 1, transport: .virtual)
            try await startGate.pass()
            if failsToStart { throw EngineFailure() }
        }

        func stop(onLoadingModel: @escaping (Bool) -> Void) async throws -> String {
            let trace = self.trace
            self.trace = nil
            self.onLoadingModel = onLoadingModel
            trace?.samples = samples
            commitsWhileStopping.forEach { onCommit?($0) }
            await Task.yield()
            try await stopGate.pass()
            if failsToStop { throw EngineFailure() }
            trace?.rawTranscript = transcript
            trace?.processedTranscript = transcript
            return transcript
        }

        func cancel() async {
            cancelCount += 1
            trace = nil
            try? await cancelGate.pass()
        }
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

        /// What each synthetic Command-V found on the pasteboard.
        private(set) var pasted: [String] = []
        private(set) var pillStates: [RecordingPillState] = []
        private(set) var states: [SayTypeState] = []
        let permissionGate = Gate(), pasteGate = Gate()
        private(set) var notice: String?
        var frontmost: pid_t = 100
        let workspace = NotificationCenter()
        var currentState: SayTypeState { state }
        var clipboard: String? { board.string(forType: .string) }

        init(
            sampleCount: Int,
            limits: DebugSessionStore.Limits = .init(),
            deliveryMode: DictationDeliveryMode = .pasteAtEnd,
            liveRestoreDelay: Duration = .zero
        ) {
            directory = root.appendingPathComponent("sessions", isDirectory: true)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // A suite named by path keeps its plist out of the user's Preferences folder.
            suite = root.appendingPathComponent("defaults").path
            defaults = UserDefaults(suiteName: suite)!
            DictationModePreferences.set(.bilingual, in: defaults)
            DictationDeliveryModePreferences.set(deliveryMode, in: defaults)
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
                        pasted.append(board.string(forType: .string) ?? "")
                    },
                    waitBeforePaste: { [pasteGate] in try await pasteGate.pass() },
                    restoreDelay: .zero
                ),
                requestMicrophoneAccess: { [permissionGate] in try await permissionGate.pass() },
                makeDebugStore: { [unowned self] in
                    storeCount += 1
                    let store = DebugSessionStore(directory: directory, limits: limits, log: { AppLog.write($0) })
                    self.store = store
                    return store
                },
                makeEmitter: { [unowned self] isTargetActive, awaitPriorRestore in
                    StreamingTextEmitter(
                        pasteboard: board,
                        timing: StreamingPasteTiming(
                            settleDelay: .zero, interKeyDelay: .zero, minimumChunkSpacing: .zero,
                            restoreDelay: liveRestoreDelay
                        ),
                        isAccessibilityTrusted: { true },
                        isTargetActive: isTargetActive,
                        awaitPriorRestore: awaitPriorRestore,
                        sendPaste: { [unowned self] in
                            if pasteFails { throw PasteError.eventCreationFailed }
                            pastedAt = .now
                            pasted.append(board.string(forType: .string) ?? "")
                        }
                    )
                },
                frontmostProcessID: { [unowned self] in frontmost },
                workspaceNotifications: workspace,
                stateChanged: { [unowned self] in
                    state = $0
                    states.append($0)
                }
            )
            coordinator.onPillStateChanged = { [unowned self] in pillStates.append($0) }
            coordinator.onStatusNoticeChanged = { [unowned self] in notice = $0 }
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

        func wait(_ done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(10)
            while !done() {
                SayTypeCaptureChecks.expect(ContinuousClock.now < deadline, "timed out waiting for the coordinator")
                await Task.yield()
            }
        }

        var isRecording: Bool { if case .recording = state { true } else { false } }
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

        /// Lets queued main-actor work run.
        func settle() async { for _ in 0..<200 { await Task.yield() } }

        func activate(_ processID: pid_t) async {
            frontmost = processID
            workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
            try? await Task.sleep(for: .milliseconds(20)) // Delivered through the main queue.
            await settle()
        }

        func copy(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }

        @discardableResult
        func setDeliveryMode(_ mode: DictationDeliveryMode) -> Bool { coordinator.setDeliveryMode(mode) }

        func toggle() { coordinator.toggle() }
        func setFailure(_ message: String) { coordinator.setFailure(message) }
        func readyForModalAlert() async -> Bool { await coordinator.readyForModalAlert() }

        func deferQuit(_ reply: @escaping @MainActor () -> Void = {}) -> Bool {
            coordinator.deferTerminationIfPasting(reply)
        }

        /// Asks again after each reply, like `AppDelegate.applicationShouldTerminate`.
        func quit() async {
            while true {
                var replied = false
                guard deferQuit({ replied = true }) else { return }
                await wait { replied }
            }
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
        await checkLiveTypingSession()
        try await checkSegmentPipeline()
        try await checkLiveTyping()
        try await checkLiveTypingInterruptions()
        await checkOverlappingStarts()
        try await checkOverlappingStops()
        await checkLiveTypingQuitAndAlerts()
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
        // The default, `.continual`, would type into whichever app is really frontmost.
        DictationDeliveryModePreferences.set(.pasteAtEnd, in: defaults)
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

    /// Order, focus, Quit and close, without a coordinator or an engine.
    @MainActor
    static func checkLiveTypingSession() async {
        let board = NSPasteboard.withUniqueName()
        cleanup = { board.releaseGlobally() }
        defer { cleanup(); cleanup = {} }
        let workspace = NotificationCenter()
        var frontmost: pid_t = 100
        var pasted: [String] = []
        var pauses: [LiveTypingPauseReason?] = []
        var isTrusted = true
        var prompts = 0

        func seed() {
            board.clearContents()
            board.setString("user clipboard", forType: .string)
            frontmost = 100
            pasted = []
            pauses = []
        }
        func makeSession(capsLock: Bool = false) -> LiveTypingSession {
            LiveTypingSession(
                target: TypingTarget(processID: 100, frontmostProcessID: { frontmost }),
                capsLock: capsLock,
                notificationCenter: workspace,
                makeEmitter: { isTargetActive, awaitPriorRestore in
                    StreamingTextEmitter(
                        pasteboard: board,
                        timing: StreamingPasteTiming(
                            settleDelay: .zero, interKeyDelay: .zero, minimumChunkSpacing: .zero,
                            restoreDelay: .milliseconds(50)
                        ),
                        isAccessibilityTrusted: { isTrusted },
                        isTargetActive: isTargetActive,
                        awaitPriorRestore: awaitPriorRestore,
                        sendPaste: { pasted.append(board.string(forType: .string) ?? "") }
                    )
                },
                awaitPriorRestore: {},
                promptForAccessibility: { prompts += 1 },
                onPauseChanged: { pauses.append($0) }
            )
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
        func activate(_ processID: pid_t) async {
            frontmost = processID
            workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
            await settle() // Delivered through the main queue.
        }

        // Committed phrases, then the tail, in order. Caps Lock applies to each.
        seed()
        var session = makeSession(capsLock: true)
        expect(!session.isPasteActive && !session.isRestorePending, "a new session owns the clipboard")
        session.commit("one"); session.commit(" two")
        expect(session.isPasteActive == false, "text that was not handed over yet must not delay Quit")
        let completion = await session.finish(tail: " three")
        expect(completion == .delivered && pasted == ["ONE", " TWO", " THREE"], "wrong typing order")
        expect(session.deliveredText == "ONE TWO THREE", "wrong delivered text")
        expect(session.isRestorePending && session.isPasteActive, "closing must be visible before any suspension")
        await session.awaitPendingRestore()
        expect(board.string(forType: .string) == "user clipboard", "the clipboard was not restored")
        expect(!session.isPasteActive && !session.isRestorePending, "a closed session still blocks Quit")

        // Held while another app is frontmost, typed on return.
        seed()
        session = makeSession()
        session.commit("a")
        await activate(200)
        session.commit("b")
        await activate(100)
        expect(pasted == ["a", "b"] && pauses == [.windowSwitched, nil], "focus pause lost or reordered text")

        // Cancel drops queued text. Waiting before it returns at once.
        await session.awaitPendingRestore()
        expect(session.isPasteActive && !session.isRestorePending, "a running session must owe a restore")
        frontmost = 200
        session.commit("never")
        session.cancel()
        session.commit("late")
        await session.awaitPendingRestore()
        expect(pasted == ["a", "b"], "a cancelled session typed text")
        expect(board.string(forType: .string) == "user clipboard", "cancel did not restore the clipboard")

        // Stopping while another app is frontmost types nothing.
        seed()
        session = makeSession()
        frontmost = 200
        let elsewhere = await session.finish(tail: "held")
        await session.awaitPendingRestore()
        expect(elsewhere == .undelivered(.windowSwitched) && pasted.isEmpty, "text was typed into another app")
        expect(
            session.summary == .init(segments: 1, undeliveredCharacters: 4, windowSwitchPauses: 1),
            "wrong counts after a focus pause"
        )
        expect(board.string(forType: .string) == "user clipboard", "a focus pause lost the clipboard")

        // The user's copy is permanent, replaces a focus pause, and is never overwritten.
        seed()
        session = makeSession()
        session.commit("a")
        await settle()
        board.clearContents()
        board.setString("copied", forType: .string)
        await activate(200)
        session.commit("b")
        await activate(100)
        await activate(200)
        await activate(100)
        let taken = await session.finish(tail: "c")
        await session.awaitPendingRestore()
        expect(taken == .undelivered(.clipboardChanged) && pasted == ["a"], "typing went on after the user copied")
        expect(pauses == [.windowSwitched, nil, .clipboardChanged], "a clipboard pause must be permanent")
        expect(board.string(forType: .string) == "copied", "the user's copy was overwritten")
        expect(
            session.summary == .init(
                segments: 3, deliveredSegments: 1, undeliveredCharacters: 2, windowSwitchPauses: 1, clipboardTaken: true
            ),
            "wrong counts after a clipboard pause"
        )

        // Missing Accessibility prompts once, keeps the text, and is tried again on stop.
        seed()
        isTrusted = false
        session = makeSession()
        session.commit("a")
        await settle()
        session.commit("b")
        await settle()
        expect(pauses == [.pasteFailed, nil, .pasteFailed] && prompts == 1, "wrong Accessibility prompts")
        isTrusted = true
        let retried = await session.finish(tail: "")
        await session.awaitPendingRestore()
        expect(retried == .delivered && pasted == ["a", "b"], "a failed paste lost or reordered text")
        expect(
            session.summary == .init(segments: 2, deliveredSegments: 2, pasteFailurePauses: 2),
            "wrong counts after a failed paste"
        )
        print("Live typing keeps order across focus, clipboard and paste failures")
    }

    /// Bilingual live typing with a scripted decoder: order, joining of queued phrases, and the tail.
    @MainActor
    static func checkSegmentPipeline() async throws {
        actor Decoder {
            private(set) var lengths: [Int] = []
            private var gate: CheckedContinuation<Void, Never>?
            private var holdsNext = false
            var fails = false
            func hold() { holdsNext = true }
            func setFails() { fails = true }
            func release() { gate?.resume(); gate = nil }
            func decode(_ samples: [Float]) async throws -> DecodedSegment {
                lengths.append(samples.count)
                let number = lengths.count
                if holdsNext {
                    holdsNext = false
                    await withCheckedContinuation { gate = $0 }
                }
                if fails { throw EngineFailure() }
                let chunk = Qwen3ChunkDecodingStats(promptTokens: 10, generatedTokens: number, maxTokens: 50, stopReason: .eos)
                return DecodedSegment(
                    text: "Part \(number).", detectedLanguage: "English",
                    stats: Qwen3DecodingStats(perChunk: [chunk]), processingSeconds: 0.5
                )
            }
        }
        @MainActor
        final class Run {
            let buffer = SampleAccumulator(uncommittedSampleCap: BilingualSegmentPipeline.uncommittedSampleCap)
            let decoder = Decoder()
            var committed: [String] = []
            var errors = 0
            private(set) var pipeline: BilingualSegmentPipeline!
            init(trace: DictationSessionTrace? = nil) {
                pipeline = BilingualSegmentPipeline(
                    accumulator: buffer, vocabulary: DomainVocabulary(terms: []), trace: trace,
                    decode: { [decoder] in try await decoder.decode($0) },
                    onCommit: { [unowned self] in committed.append($0) },
                    onError: { [unowned self] _ in errors += 1 }
                )
            }
            /// Two seconds of sound, then one of silence: one sealed phrase.
            func speak(silence: Int = 16_000) {
                for (count, level) in [(32_000, Float(0.1)), (silence, 0)] where count > 0 {
                    (0..<count).map { $0 % 2 == 0 ? level : -level }.withUnsafeBufferPointer(buffer.append)
                    pipeline.ingest()
                }
            }
            func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
        }

        var run = Run()
        run.speak()
        await run.settle()
        expect(run.committed == ["Part 1."], "a phrase was not committed after its pause")
        expect(run.buffer.oldestAvailableSample > 32_000, "decoded audio was kept")

        // Three phrases queue up behind a busy decoder and become one decode.
        await run.decoder.hold()
        run.speak()
        await run.settle()
        for _ in 0..<3 { run.speak() }
        expect(run.buffer.oldestAvailableSample < 110_000, "queued audio was discarded")
        await run.decoder.release()
        await run.settle()
        expect(run.committed == ["Part 1.", " Part 2.", " Part 3."], "wrong phrases after a busy decoder")
        let lengths = await run.decoder.lengths
        expect(lengths.count == 3 && lengths[2] > 3 * 32_000 && lengths[2] < 3 * 40_000, "queued phrases were not joined")

        // The unfinished phrase comes back from stop and is not committed.
        // Its audio reaches the buffer just before stop, so only `sealInput` reads it.
        (0..<32_000).map { $0 % 2 == 0 ? Float(0.1) : -0.1 }.withUnsafeBufferPointer(run.buffer.append)
        run.pipeline.sealInput()
        expect(run.pipeline.hasWork, "the tail was not queued")
        let tail = try await run.pipeline.drain()
        let tailLength = await run.decoder.lengths.last ?? 0
        expect(tailLength > 31_000, "the tail lost its audio: \(tailLength) samples")
        expect(tail == " Part 4." && run.committed.count == 3, "wrong tail")
        expect(run.pipeline.stats.chunks == 4 && run.pipeline.stats.generatedTokens == 10, "wrong total stats")
        expect(run.pipeline.processingSeconds == 2, "wrong total processing time")

        // Joined audio never exceeds 30 s.
        run = Run()
        await run.decoder.hold()
        run.speak()
        await run.settle()
        for _ in 0..<18 { run.speak() }
        await run.decoder.release()
        await run.settle()
        let joined = await run.decoder.lengths
        expect(joined.count == 3 && joined.allSatisfy { $0 <= 480_000 }, "a joined decode was too long")
        expect(run.errors == 0, "unexpected pipeline error")

        // Silence needs no decode.
        run = Run()
        [Float](repeating: 0, count: 160_000).withUnsafeBufferPointer(run.buffer.append)
        run.pipeline.sealInput()
        expect(!run.pipeline.hasWork, "silence was queued")
        let silence = try await run.pipeline.drain()
        expect(silence.isEmpty, "silence produced text")

        // An error while recording is reported once. During stop it is thrown instead.
        run = Run()
        await run.decoder.setFails()
        run.speak()
        await run.settle()
        run.speak()
        await run.settle()
        expect(run.errors == 1, "expected one reported error")
        run = Run()
        await run.decoder.setFails()
        run.speak(silence: 0)
        run.pipeline.sealInput()
        do { _ = try await run.pipeline.drain(); expect(false, "drain hid the failure") } catch {}
        expect(run.errors == 0, "a failure during stop was reported twice")

        // Nothing is committed after a cancel.
        run = Run()
        await run.decoder.hold()
        run.speak()
        await run.settle()
        run.pipeline.cancel()
        await run.decoder.release()
        await run.settle()
        expect(run.committed.isEmpty, "a cancelled recording typed text")

        // Developer capture records phrases as they are decoded, and the tail.
        let suite = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-pipeline-\(UUID().uuidString)").path
        let defaults = UserDefaults(suiteName: suite)!
        cleanup = {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defer { cleanup(); cleanup = {} }
        defaults.set(true, forKey: DebugCaptureOptions.sessionsKey)
        let trace = DictationSessionTrace.begin(mode: .bilingual, deliveryMode: .continual, defaults: defaults)
        run = Run(trace: trace)
        run.speak()
        await run.settle()
        expect(trace?.processedTranscript == "Part 1.", "an interrupted recording would lose its phrases")
        run.speak(silence: 0)
        run.pipeline.sealInput()
        _ = try await run.pipeline.drain()
        expect(trace?.rawTranscript == "Part 1.\nPart 2.", "wrong raw transcript")
        expect(trace?.processedTranscript == "Part 1. Part 2.", "wrong processed transcript")
        expect(
            trace?.decoding == .init(stats: run.pipeline.stats, detectedLanguage: "English", processingSeconds: 1),
            "wrong decoding stats"
        )
        print("Segment pipeline keeps order, joins queued phrases up to 30 s, and returns the tail")
    }

    @MainActor
    static func checkLiveTyping() async throws {
        let h = Harness(sampleCount: 16_000, deliveryMode: .continual)
        defer { h.finish() }
        h.copy("user clipboard")
        h.set(sessions: true, audio: false)

        await h.start()
        expect(h.engine.deliveryMode == .continual, "the engine got the wrong delivery mode")
        expect(h.pillStates.prefix(2) == [.preparing, .listening(badge: "", level: 0)], "wrong first pill states")
        expect(!h.setDeliveryMode(.pasteAtEnd), "the delivery mode changed while recording")
        h.engine.onAudioLevel?(0.5)
        expect(h.pillStates.last == .listening(badge: "", level: 0.5), "the level did not reach the pill")
        h.engine.onCommit?("One.")
        h.engine.onCommit?(" Two.")
        await h.settle()
        expect(h.pasted.count == 2, "phrases were not typed while recording")
        if case .recording = h.currentState {} else { expect(false, "typing left the recording state") }

        // Commits made during stop come before the tail.
        h.engine.commitsWhileStopping = [" Three."]
        h.engine.transcript = " \(transcript)"
        await h.stop()
        h.engine.commitsWhileStopping = []
        await h.quit()
        expect(h.clipboard == "user clipboard", "the clipboard was not restored")
        var record = try h.record(h.newFiles().json[0])
        func typed(_ text: String) -> String {
            TranscriptCapitalization.applyingCapsLock(to: text, enabled: record["capsLock"] as! Bool)
        }
        expect(h.pasted == ["One.", " Two.", " Three.", " \(transcript)"].map(typed), "wrong order: \(h.pasted.count)")
        expect(record["outcome"] as? String == "pasted", "wrong live outcome")
        expect(record["deliveryMode"] as? String == "continual", "missing delivery mode")
        expect(record["pastedText"] as? String == h.pasted.joined(), "wrong live pasted text")
        expect((record["stopToPasteMs"] as? Double ?? -1) > 0, "missing live stopToPasteMs")
        let live = record["liveTyping"] as? [String: Any]
        expect(live?["segments"] as? Int == 4 && live?["deliveredSegments"] as? Int == 4, "wrong live counts")
        expect(h.pillStates.suffix(2) == [.finishing, .finished], "wrong last pill states")

        // Nothing after stop: no latency to report.
        h.engine.transcript = ""
        await h.start()
        h.engine.onCommit?("Only.")
        await h.settle()
        await h.stop()
        record = try h.record(h.newFiles().json[0])
        expect(record["outcome"] as? String == "pasted" && record["stopToPasteMs"] == nil, "latency without a tail")

        // Silence.
        await h.start(); await h.stop()
        record = try h.record(h.newFiles().json[0])
        expect(record["outcome"] as? String == "empty", "silence must be empty")

        // A late callback from a finished dictation is ignored.
        let lateCommit = h.engine.onCommit, lateError = h.engine.onError
        await h.start()
        let before = h.pasted.count
        lateCommit?("late"); lateError?(EngineFailure())
        await h.settle()
        expect(h.pasted.count == before, "a finished dictation typed text")
        if case .recording = h.currentState {} else { expect(false, "a finished dictation stopped a new one") }
        await h.stop()
        h.engine.transcript = transcript
    }

    @MainActor
    static func checkLiveTypingInterruptions() async throws {
        let h = Harness(sampleCount: 16_000, deliveryMode: .continual)
        defer { h.finish() }
        h.set(sessions: true, audio: false)
        h.engine.transcript = ""

        // Leaving pauses, returning types the held text in order.
        h.copy("user clipboard")
        await h.start()
        h.engine.onCommit?("a")
        await h.settle()
        await h.activate(200)
        expect(h.pillStates.last == .paused(reason: .windowSwitched), "the pill does not show the pause")
        expect(h.notice == "Window switched — live typing paused", "the menu does not show the pause")
        h.engine.onCommit?("b"); h.engine.onCommit?("c")
        await h.settle()
        expect(h.pasted.count == 1, "typed into the wrong app")
        await h.activate(100)
        expect(h.pasted.map { $0.lowercased() } == ["a", "b", "c"], "held text was lost or reordered")
        expect(h.notice == nil && h.pillStates.last == .listening(badge: "", level: 0), "the pause was not cleared")

        // Stopping elsewhere types nothing more and restores the clipboard.
        await h.activate(200)
        h.engine.onCommit?("d")
        h.engine.transcript = "tail"
        await h.stop()
        h.engine.transcript = ""
        expect(h.pasted.count == 3, "stop typed into the wrong app")
        let stopped = "Stopped — focus changed, remaining text not pasted"
        expect(h.currentState == .failed(message: stopped), "wrong focus message")
        expect(h.pillStates.last == .failed(message: stopped), "the pill does not explain the stop")
        await h.quit()
        expect(h.clipboard == "user clipboard", "focus stop did not restore the clipboard")
        var record = try h.record(h.newFiles().json[0])
        var live = record["liveTyping"] as? [String: Any]
        expect(record["outcome"] as? String == "paste_failed", "wrong focus outcome")
        expect((record["pastedText"] as? String)?.lowercased() == "abc", "wrong typed text after focus stop")
        expect(live?["undeliveredCharacters"] as? Int == 5 && live?["windowSwitchPauses"] as? Int == 2, "wrong counts")

        // The user's copy always wins, including on stop.
        h.frontmost = 100
        await h.start()
        h.engine.onCommit?("a")
        await h.settle()
        h.copy("copied meanwhile")
        h.engine.onCommit?("b")
        await h.settle()
        expect(h.pillStates.last == .paused(reason: .clipboardChanged), "the pill does not show the copy")
        expect(h.notice == "Clipboard changed — live typing paused", "the menu does not show the copy")
        await h.activate(200); await h.activate(100)
        expect(h.pasted.count == 4, "typing resumed after the user copied")
        await h.stop()
        await h.quit()
        expect(h.clipboard == "copied meanwhile", "the user's copy was replaced")
        record = try h.record(h.newFiles().json[0])
        live = record["liveTyping"] as? [String: Any]
        expect(live?["clipboardTaken"] as? Bool == true, "the copy was not recorded")

        // A failed paste is retried with the next phrase.
        await h.start()
        h.pasteFails = true
        h.engine.onCommit?("x")
        await h.settle()
        expect(h.pillStates.last == .paused(reason: .pasteFailed), "a failed paste was hidden")
        h.pasteFails = false
        h.engine.onCommit?("y")
        await h.settle()
        expect(h.pasted.suffix(2).map { $0.lowercased() } == ["x", "y"], "a failed phrase was lost")

        // Losing the microphone keeps typed text and restores the clipboard.
        await h.interrupt()
        await h.quit()
        expect(h.currentState == .failed(message: "Dictation ended early. engine failed"), "wrong interruption message")
        expect(h.clipboard == "copied meanwhile", "interruption did not restore the clipboard")
        record = try h.record(h.newFiles().json[0])
        expect(record["outcome"] as? String == "interrupted", "wrong interruption outcome")
        expect((record["pastedText"] as? String)?.lowercased() == "xy", "interruption lost the typed text")

        // Recognition fails on stop: what was recognized before is still typed.
        await h.start()
        h.engine.failsToStop = true
        h.engine.commitsWhileStopping = ["z"]
        await h.stop()
        h.engine.failsToStop = false
        h.engine.commitsWhileStopping = []
        expect(h.pasted.last?.lowercased() == "z", "text recognized before the failure was lost")
        record = try h.record(h.newFiles().json[0])
        expect(record["outcome"] as? String == "transcription_failed", "wrong failure outcome")
    }

    /// Runs `resume`, which lets something left over from an earlier dictation continue, and checks
    /// that the current recording does not notice. Then stops it and checks that it pasted.
    @MainActor
    static func expectUndisturbed(
        _ h: Harness, _ name: String, line: UInt = #line, by resume: () -> Void
    ) async {
        expect(h.isRecording, "\(name): the new dictation is not recording", line: line)
        let (starts, cancels, pastes) = (h.engine.startCount, h.engine.cancelCount, h.pasted.count)
        let (states, pills) = (h.states.count, h.pillStates.count)
        resume()
        await h.settle()
        expect(h.engine.startCount == starts, "\(name): the engine was started again", line: line)
        expect(h.engine.cancelCount == cancels, "\(name): the new engine was cancelled", line: line)
        expect(h.pasted.count == pastes, "\(name): the old dictation pasted", line: line)
        expect(h.states.count == states && h.pillStates.count == pills, "\(name): the state changed", line: line)

        h.engine.transcript = "new"
        await h.stop()
        h.engine.transcript = transcript
        expect(h.pasted.count == pastes + 1, "\(name): the new dictation did not paste once", line: line)
        expect(h.pasted.last?.lowercased() == "new", "\(name): wrong text", line: line)
        if case .finished = h.currentState {} else { expect(false, "\(name): the new dictation failed", line: line) }
        await h.quit()
        expect(h.clipboard == "user clipboard", "\(name): the clipboard was not restored", line: line)
    }

    /// `setFailure` ends the busy state while a start is suspended, so the user can start again.
    @MainActor
    static func checkOverlappingStarts() async {
        let hotkey = "Hotkey unavailable"
        for mode in [DictationDeliveryMode.pasteAtEnd, .continual] {
            let h = Harness(sampleCount: 16, deliveryMode: mode)
            defer { h.finish() }
            h.copy("user clipboard")

            /// Starts a dictation that stays suspended in `gate`, then fails it from outside.
            func startAndFail(in gate: Gate) async {
                gate.holds = 1
                let held = gate.held
                h.toggle()
                await h.wait { gate.held == held + 1 }
                h.setFailure(hotkey)
                expect(h.pillStates.last == .hidden, "\(mode): an abandoned start left the pill open")
            }

            for (place, gate) in [("permission prompt", h.permissionGate), ("engine start", h.engine.startGate)] {
                for error in [nil, EngineFailure()] as [EngineFailure?] {
                    let name = "\(mode), \(place), \(error == nil ? "returns" : "throws")"

                    // A newer dictation is recording.
                    await startAndFail(in: gate)
                    await h.start()
                    await expectUndisturbed(h, name) { gate.release(throwing: error) }

                    // Nothing else was started: clean up, and keep the message from `setFailure`.
                    await startAndFail(in: gate)
                    await h.settle()
                    let (starts, cancels) = (h.engine.startCount, h.engine.cancelCount)
                    gate.release(throwing: error)
                    await h.settle()
                    expect(h.engine.startCount == starts, "\(name): an abandoned start reached the engine")
                    expect(h.engine.cancelCount > cancels, "\(name): an abandoned start left the engine running")
                    expect(h.currentState == .failed(message: hotkey), "\(name): the failure was overwritten")
                    await h.start()
                    await expectUndisturbed(h, "\(name), afterwards") {}
                }
            }

            // Both starts are inside the engine at once.
            await startAndFail(in: h.engine.startGate)
            h.engine.startGate.holds = 1
            h.toggle()
            await h.wait { h.engine.startGate.held == 2 }
            let cancels = h.engine.cancelCount
            h.engine.startGate.release()
            await h.settle()
            expect(h.currentState == .preparing, "\(mode): the old start ended the new one")
            expect(h.engine.cancelCount == cancels, "\(mode): the old start cancelled the new one")
            h.engine.startGate.release()
            await h.wait { h.isRecording }
            await expectUndisturbed(h, "\(mode), both starting") {}

            // A start waits for the cancel of the recording before it. Replaced there, it does nothing.
            await h.start()
            h.setFailure(hotkey)
            h.engine.cancelGate.holds = 1
            let starts = h.engine.startCount
            h.toggle()
            await h.wait { h.engine.cancelGate.held == 1 }
            h.setFailure(hotkey)
            h.toggle()
            await h.settle()
            expect(h.engine.startCount == starts, "\(mode): a start did not wait for the cancel before it")
            h.engine.cancelGate.release()
            await h.wait { h.isRecording }
            await h.settle()
            expect(h.engine.startCount == starts + 1, "\(mode): a replaced start reached the engine")
            await expectUndisturbed(h, "\(mode), waiting for a cancel") {}

            // An engine error after `setFailure` still closes the recording.
            await h.start()
            h.setFailure(hotkey)
            let before = h.engine.cancelCount
            h.engine.onError?(EngineFailure())
            await h.settle()
            expect(h.engine.cancelCount == before + 1, "\(mode): a broken recording was left open")
            expect(h.currentState == .failed(message: "engine failed"), "\(mode): the engine error was hidden")
        }
        print("An abandoned start never touches a newer dictation")
    }

    /// The same while a stop is suspended.
    @MainActor
    static func checkOverlappingStops() async throws {
        for mode in [DictationDeliveryMode.pasteAtEnd, .continual] {
            let h = Harness(sampleCount: 16, deliveryMode: mode)
            defer { h.finish() }
            h.copy("user clipboard")
            h.set(sessions: true, audio: false)

            /// Stops a recording that stays suspended in `gate`, then fails it from outside.
            func stopAndFail(in gate: Gate) async {
                await h.start()
                if mode == .continual {
                    h.engine.onCommit?("typed") // The clipboard now holds dictated text.
                    await h.settle()
                }
                gate.holds = 1
                h.toggle()
                await h.wait { gate.held == 1 }
                h.setFailure("Hotkey unavailable")
            }
            func expectInterrupted(_ name: String) throws {
                let outcomes = try h.newFiles().json.map { try h.record($0)["outcome"] as? String }
                expect(Set(outcomes) == ["interrupted", "pasted"] && outcomes.count == 2, "\(name): wrong captures")
            }

            for error in [nil, EngineFailure()] as [EngineFailure?] {
                let name = "\(mode), stop \(error == nil ? "returns" : "throws")"
                await stopAndFail(in: h.engine.stopGate)
                let lateCommit = h.engine.onCommit
                await h.start()
                await expectUndisturbed(h, name) {
                    lateCommit?("late")
                    h.engine.stopGate.release(throwing: error)
                }
                try expectInterrupted(name)
            }

            // Both are stopping. The old one must not show its model loading, or its text.
            await stopAndFail(in: h.engine.stopGate)
            let oldLoading = h.engine.onLoadingModel
            await h.start()
            h.engine.stopGate.holds = 1
            h.toggle()
            await h.wait { h.engine.stopGate.held == 2 }
            let (states, pastes, cancels) = (h.states.count, h.pasted.count, h.engine.cancelCount)
            oldLoading?(true)
            h.engine.stopGate.release()
            await h.settle()
            expect(h.states.count == states, "\(mode): the old stop changed the state")
            expect(h.pasted.count == pastes && h.engine.cancelCount == cancels, "\(mode): the old stop went on")
            h.engine.stopGate.release()
            await h.wait { if case .finished = h.currentState { true } else { false } }
            expect(h.pasted.count == pastes + 1, "\(mode): the new dictation did not paste once")
            await h.quit()
            try expectInterrupted("\(mode), both stopping")

            // Without a newer dictation the text is still delivered.
            await stopAndFail(in: h.engine.stopGate)
            h.engine.stopGate.release()
            await h.wait { if case .finished = h.currentState { true } else { false } }
            expect(h.pasted.last?.lowercased() == transcript, "\(mode): a failure elsewhere lost the dictation")
            await h.quit()

            if mode == .pasteAtEnd {
                // The transcript is on the clipboard, but Command-V was not sent yet.
                _ = h.newFiles()
                await stopAndFail(in: h.pasteGate)
                await h.start()
                await expectUndisturbed(h, "\(mode), before the paste") { h.pasteGate.release() }
                try expectInterrupted("\(mode), before the paste")
            }
        }
        print("A replaced stop never pastes, cancels or changes the state")
    }

    /// Quit and modal alerts treat live typing like a classic paste.
    @MainActor
    static func checkLiveTypingQuitAndAlerts() async {
        let h = Harness(sampleCount: 16, deliveryMode: .continual, liveRestoreDelay: .milliseconds(100))
        defer { h.finish() }
        h.engine.transcript = ""
        h.copy("user clipboard")
        expect(!h.deferQuit(), "an idle app must quit at once")
        await h.start()
        expect(!h.deferQuit(), "a dictation that typed nothing must not delay Quit")

        // Quit while recording: one reply, no more text, no new dictation, clipboard back.
        h.engine.onCommit?("a")
        await h.settle()
        expect(h.pasted.count == 1 && h.clipboard != "user clipboard", "the phrase was not typed")
        expect(await !h.readyForModalAlert(), "an alert may interrupt live typing")
        var replies: [String] = []
        expect(h.deferQuit { replies.append("first") }, "Quit must wait for the clipboard")
        expect(h.deferQuit { replies.append("second") }, "a repeated Quit must wait too")
        h.engine.onCommit?("dropped")
        h.toggle()
        expect(replies.isEmpty, "Quit did not wait")
        await h.wait { !replies.isEmpty }
        expect(replies == ["second"], "repeated Quits must get one reply")
        expect(h.pasted.count == 1, "text was typed after Quit")
        expect(h.clipboard == "user clipboard", "Quit abandoned the clipboard")
        expect(h.currentState == .idle && !h.deferQuit(), "the second Quit must go through")

        // Quit during the restore window after a normal stop.
        await h.start()
        h.engine.onCommit?("b")
        await h.settle()
        await h.stop()
        expect(h.clipboard != "user clipboard", "the read window was cut short")
        await h.quit()
        expect(h.clipboard == "user clipboard", "Quit cut the restore window short")

        // An alert waits for the same window and is then allowed.
        await h.start()
        h.engine.onCommit?("c")
        await h.settle()
        await h.stop()
        expect(await h.readyForModalAlert(), "the alert was lost")
        expect(h.clipboard == "user clipboard", "an alert may open before the clipboard is restored")

        // `setFailure` ends the busy state, not the dictation. Alerts still wait, and the next
        // dictation must not take the previous text for the user's clipboard.
        await h.start()
        h.engine.onCommit?("d")
        await h.settle()
        h.setFailure("Hotkey unavailable")
        expect(await !h.readyForModalAlert(), "an alert may interrupt live typing after a hotkey failure")
        await h.start()
        h.engine.onCommit?("e")
        await h.settle()
        await h.stop()
        await h.quit()
        expect(h.clipboard == "user clipboard", "dictated text was taken for the user's clipboard")
        print("Quit and modal alerts wait for live typing")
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
