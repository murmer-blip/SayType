import Darwin
import Dispatch
import Foundation
import SayTypeCore
import os

enum DebugCaptureChecks {
    static func run() {
        checkSwitches()
        checkWAVBytes()
        checkWAVQuantization()
        checkFileStems()
        checkSwitchCombinations()
        checkEmptySamples()
        checkPermissions()
        checkRings()
        checkPruneAfterFailedWrite()
        checkRefusedDirectories()
        checkJSONRoundTrip()
        checkOmittedKeys()
        checkLiveTypingKeys()
        checkBacklogDrop()
        checkLogPrivacy()
    }

    // MARK: Switches

    private static func checkSwitches() {
        expect(DebugCaptureOptions.sessionsKey == "debugCaptureSessions")
        expect(DebugCaptureOptions.audioKey == "debugCaptureAudio")

        withDefaults { defaults in
            expect(DebugCaptureOptions.current(in: defaults) == DebugCaptureOptions(sessions: false, audio: false))
            expect(!DebugCaptureOptions.current(in: defaults).isEnabled)
        }
        // Setting one key must leave the other at its default, so neither implies the other.
        withDefaults { defaults in
            defaults.set(true, forKey: "debugCaptureSessions")
            expect(DebugCaptureOptions.current(in: defaults) == DebugCaptureOptions(sessions: true, audio: false))
        }
        withDefaults { defaults in
            defaults.set(true, forKey: "debugCaptureAudio")
            expect(DebugCaptureOptions.current(in: defaults) == DebugCaptureOptions(sessions: false, audio: true))
        }
        withDefaults { defaults in
            for sessions in [false, true] {
                for audio in [false, true] {
                    defaults.set(sessions, forKey: "debugCaptureSessions")
                    defaults.set(audio, forKey: "debugCaptureAudio")
                    let options = DebugCaptureOptions.current(in: defaults)
                    expect(options.sessions == sessions)
                    expect(options.audio == audio)
                    expect(options.isEnabled == (sessions || audio))
                }
            }
        }
    }

    // MARK: WAV

    private static func checkWAVBytes() {
        let expected: [UInt8] = [
            0x52, 0x49, 0x46, 0x46, // "RIFF"
            0x28, 0x00, 0x00, 0x00, // 36 + 4
            0x57, 0x41, 0x56, 0x45, // "WAVE"
            0x66, 0x6D, 0x74, 0x20, // "fmt "
            0x10, 0x00, 0x00, 0x00, // fmt chunk size 16
            0x01, 0x00, // PCM
            0x01, 0x00, // mono
            0x80, 0x3E, 0x00, 0x00, // 16000 Hz
            0x00, 0x7D, 0x00, 0x00, // 32000 bytes/s
            0x02, 0x00, // block align
            0x10, 0x00, // 16 bits
            0x64, 0x61, 0x74, 0x61, // "data"
            0x04, 0x00, 0x00, 0x00, // payload bytes
            0x00, 0x40, // 0.5 -> 16384
            0x00, 0xC0, // -0.5 -> -16384
        ]
        expect(PCM16WAV.headerByteCount == 44)
        expect([UInt8](PCM16WAV.encode([0.5, -0.5])) == expected)
        expect(PCM16WAV.encode([]).count == PCM16WAV.headerByteCount)
    }

    private static func checkWAVQuantization() {
        let everyValue = Array(Int16.min...Int16.max)
        expect(decodePCM(PCM16WAV.encode(everyValue.map { Float($0) / 32_768 })) == everyValue)

        let special: [(Float, Int16)] = [
            (0, 0), (-0.0, 0),
            (1, .max), (-1, .min),
            (1.5, .max), (-1.5, .min),
            (.greatestFiniteMagnitude, .max), (-.greatestFiniteMagnitude, .min),
            (.infinity, .max), (-.infinity, .min),
            (.nan, 0), (-.nan, 0), (.signalingNaN, 0),
            (.leastNonzeroMagnitude, 0),
            (0.4 / 32_768, 0), (0.6 / 32_768, 1), (-0.6 / 32_768, -1),
        ]
        expect(decodePCM(PCM16WAV.encode(special.map(\.0))) == special.map(\.1))
    }

    // MARK: File names

    private static func checkFileStems() {
        let id = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000000")!
        let cases: [(TimeInterval, String)] = [
            (1_798_827_330.123, "20270101T181530.123Z"),
            (1_798_827_330, "20270101T181530.000Z"),
            (1_798_827_330.0004, "20270101T181530.000Z"),
            (1_798_827_330.9994, "20270101T181530.999Z"),
            (1_798_827_330.9996, "20270101T181531.000Z"),
            (1_798_761_599.9996, "20270101T000000.000Z"), // Carries into the next year.
            (0, "19700101T000000.000Z"),
            (-0.25, "19691231T235959.750Z"),
            (-0.0004, "19700101T000000.000Z"),
            (-1, "19691231T235959.000Z"),
            (.infinity, "99991231T235959.999Z"),
            (-.infinity, "00010101T000000.000Z"),
        ]
        for (seconds, stamp) in cases {
            let stem = DebugSessionStore.fileStem(startedAt: Date(timeIntervalSince1970: seconds), id: id)
            expect(stem == "session-\(stamp)-1a2b3c4d")
        }

        // The JSON must use the same rounding as the name.
        for (seconds, _) in cases {
            withStore { store, _ in
                let record = makeRecord(startedAt: Date(timeIntervalSince1970: seconds))
                store.submit(DebugSessionCapture(options: sessionsOnly, record: record, samples: []))
                store.flush()
                let stem = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id)
                expect(names(in: store.directory) == ["\(stem).json"])
                let startedAt = jsonObject(store.directory, "\(stem).json")["startedAt"] as? String
                let compact = startedAt?.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")
                expect(compact == String(stem.dropFirst("session-".count).dropLast("-00000000".count)))
            }
        }
    }

    // MARK: Store

    private static func checkSwitchCombinations() {
        let samples: [Float] = [0.5, -0.5, 0.5, -0.5]
        for sessions in [false, true] {
            for audio in [false, true] {
                withStore { store, log in
                    let record = makeRecord()
                    let stem = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id)
                    store.submit(DebugSessionCapture(
                        options: DebugCaptureOptions(sessions: sessions, audio: audio),
                        record: record, samples: samples
                    ))
                    store.flush()

                    guard sessions || audio else {
                        expect(!exists(store.directory))
                        expect(!exists(store.directory.deletingLastPathComponent()))
                        expect(log.messages.isEmpty)
                        return
                    }
                    let expected = (sessions ? ["\(stem).json"] : []) + (audio ? ["\(stem).wav"] : [])
                    expect(names(in: store.directory) == expected)
                    expect(log.messages == ["debug capture saved \(stem) json=\(sessions) wav=\(audio)"])
                    if audio {
                        expect(contents(store.directory, "\(stem).wav") == PCM16WAV.encode(samples))
                    }
                    if sessions {
                        let stats = jsonObject(store.directory, "\(stem).json")["audio"] as? [String: Any]
                        expect(stats?["sampleCount"] as? Int == 4)
                        expect(stats?["file"] as? String == (audio ? "\(stem).wav" : nil))
                        expect(stats?.keys.contains("file") == audio)
                    }
                }
            }
        }
    }

    private static func checkEmptySamples() {
        withStore { store, _ in
            var record = makeRecord()
            // The store owns this field; a stale value must not describe audio that is not there.
            record.audio = DebugSessionRecord.Audio(
                sampleRate: 1, sampleCount: 1, durationSeconds: 1, rms: 1, peak: 1, clippedSamples: 1
            )
            let stem = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id)
            store.submit(DebugSessionCapture(options: both, record: record, samples: []))
            store.flush()
            expect(names(in: store.directory) == ["\(stem).json"])
            expect(!jsonObject(store.directory, "\(stem).json").keys.contains("audio"))
        }
        withStore { store, _ in
            store.submit(DebugSessionCapture(options: audioOnly, record: makeRecord(), samples: []))
            store.flush()
            expect(names(in: store.directory).isEmpty)
        }
    }

    private static func checkPermissions() {
        // A permissive umask must not widen anything.
        let previousMask = umask(0)
        defer { umask(previousMask) }

        for existingMode in [nil, 0o755, 0o777, 0o500] as [mode_t?] {
            withStore { store, _ in
                if let existingMode {
                    makeDirectory(store.directory)
                    expect(chmod(store.directory.path, existingMode) == 0)
                    expect(mode(of: store.directory) == existingMode)
                }
                store.submit(DebugSessionCapture(options: both, record: makeRecord(), samples: [0.25]))
                store.flush()
                expect(mode(of: store.directory) == 0o700)
                let files = names(in: store.directory)
                expect(files.count == 2)
                for file in files {
                    expect(mode(of: store.directory.appendingPathComponent(file)) == 0o600)
                }
            }
        }
    }

    private static func checkRings() {
        withStore(limits: .init(sessions: 5, audioClips: 2, pending: 8)) { store, log in
            makeDirectory(store.directory)
            let unrelated = [
                "notes.txt", "other.json", "session-bad.wav",
                "session-20200101T000000.000Z-1a2b3c4d.txt",
                "session-20200101T000000.000Z-1A2B3C4D.json",
                "session-20200101T000000.000Z-1a2b3c4d.json.bak",
                "x-session-20200101T000000.000Z-1a2b3c4d.wav",
            ]
            let leftovers = [
                ".session-20200101T000000.000Z-1a2b3c4d.json.tmp",
                ".session-20200101T000000.000Z-1a2b3c4d.wav.tmp",
            ]
            for name in unrelated + leftovers {
                try! Data(name.utf8).write(to: store.directory.appendingPathComponent(name))
            }

            let records = (0..<8).map { makeRecord(startedAt: baseDate.addingTimeInterval(Double($0))) }
            for record in records {
                store.submit(DebugSessionCapture(options: both, record: record, samples: [0.1, 0.2]))
            }
            store.flush()

            let stems = records.map { DebugSessionStore.fileStem(startedAt: $0.startedAt, id: $0.id) }
            expect(stems == stems.sorted())
            let expected = unrelated + stems.suffix(5).map { "\($0).json" } + stems.suffix(2).map { "\($0).wav" }
            expect(names(in: store.directory) == expected.sorted())
            for name in unrelated {
                expect(contents(store.directory, name) == Data(name.utf8))
            }
            expect(log.messages.count == 8)
            expect(log.messages.allSatisfy { $0.hasPrefix("debug capture saved ") })
        }
    }

    /// The WAV is written before the JSON, so a failing JSON must not let clips pile up.
    private static func checkPruneAfterFailedWrite() {
        withStore(limits: .init(sessions: 5, audioClips: 2, pending: 4)) { store, log in
            for offset in 0..<4 {
                var record = makeRecord(startedAt: baseDate.addingTimeInterval(Double(offset)))
                record.stopToPasteMs = .nan // Not representable in JSON.
                store.submit(DebugSessionCapture(options: both, record: record, samples: [0.1]))
            }
            store.flush()
            let files = names(in: store.directory)
            expect(files.count == 2)
            expect(files.allSatisfy { $0.hasSuffix(".wav") })
            expect(log.messages.count == 4)
            expect(log.messages.allSatisfy { $0.hasPrefix("debug capture failed type=") })
        }
    }

    private static func checkRefusedDirectories() {
        withStore { store, log in
            let target = store.directory.deletingLastPathComponent().appendingPathComponent("target", isDirectory: true)
            makeDirectory(target)
            expect(chmod(target.path, 0o755) == 0)
            expect(symlink(target.path, store.directory.path) == 0)

            store.submit(DebugSessionCapture(options: both, record: makeRecord(), samples: [0.1]))
            store.flush()

            expect(names(in: target).isEmpty)
            expect(mode(of: target) == 0o755)
            expect(mode(of: store.directory, type: S_IFLNK) != nil)
            expect(log.messages == ["debug capture failed errno=\(ENOTDIR)"])
        }
        withStore { store, log in
            makeDirectory(store.directory.deletingLastPathComponent())
            try! Data("keep".utf8).write(to: store.directory)
            store.submit(DebugSessionCapture(options: both, record: makeRecord(), samples: [0.1]))
            store.flush()
            expect(try! Data(contentsOf: store.directory) == Data("keep".utf8))
            expect(log.messages == ["debug capture failed errno=\(ENOTDIR)"])
        }
    }

    // MARK: JSON

    private static func checkJSONRoundTrip() {
        withStore { store, _ in
            var record = makeRecord(startedAt: Date(timeIntervalSince1970: 1_798_827_330.9996), capsLock: true)
            record.failureReason = "timeout"
            record.microphone = .init(AudioInputCandidate(
                id: 7, uid: "uid-not-recorded", name: "Test Microphone",
                inputChannelCount: 2, transport: .usb, isDefault: true
            ))
            record.decoding = .init(
                stats: Qwen3DecodingStats(perChunk: [
                    Qwen3ChunkDecodingStats(promptTokens: 89, generatedTokens: 27, maxTokens: 124, stopReason: .eos),
                    Qwen3ChunkDecodingStats(
                        promptTokens: 90, generatedTokens: 72, maxTokens: 456, stopReason: .repetitionGuard
                    ),
                ]),
                detectedLanguage: "English", processingSeconds: 0.41
            )
            record.stopToPasteMs = 742.1
            record.rawTranscript = "raw “quoted” / 你好\nline"
            record.processedTranscript = "processed"
            record.pastedText = "pasted"

            let stem = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id)
            store.submit(DebugSessionCapture(
                options: both, record: record, samples: [2, .nan, -.infinity, -1]
            ))
            store.flush()

            var expected = record
            expected.startedAt = Date(timeIntervalSince1970: 1_798_827_331) // .9996 rounds up.
            expected.audio = .init(
                sampleRate: 16_000, sampleCount: 4, durationSeconds: 4.0 / 16_000,
                rms: (5.0 / 4).squareRoot(), peak: 2, clippedSamples: 3, file: "\(stem).wav"
            )
            let decoded = decodeRecord(store.directory, "\(stem).json")
            expect(decoded == expected)
            expect(decoded.schemaVersion == 1)
            expect(decoded.build == testBuild)
            expect(decoded.microphone?.transport == "usb")
            expect(decoded.microphone?.channels == 2)
            expect(decoded.decoding?.chunks == 2)
            expect(decoded.decoding?.promptTok == 179)
            expect(decoded.decoding?.genTok == 99)
            expect(decoded.decoding?.maxTok == 580)
            expect(decoded.decoding?.stopReason == .repetitionGuard)

            let raw = jsonObject(store.directory, "\(stem).json")
            expect(Set(raw.keys) == [
                "schemaVersion", "id", "startedAt", "build", "mode", "outcome", "failureReason", "microphone",
                "audio", "decoding", "capsLock", "stopToPasteMs", "rawTranscript", "processedTranscript", "pastedText",
            ])
            expect(raw["startedAt"] as? String == "2027-01-01T18:15:31.000Z")
            expect(stem.hasPrefix("session-20270101T181531.000Z-"))
            expect((raw["microphone"] as? [String: Any]).map { Set($0.keys) }
                == ["name", "transport", "isDefault", "channels"])
        }
    }

    private static func checkOmittedKeys() {
        withStore { store, _ in
            var record = DebugSessionRecord(
                startedAt: baseDate,
                build: BuildMetadata(version: "1", build: "2", gitSHA: nil, gitDirty: nil),
                mode: .appleFollowKeyboard, outcome: .startFailed
            )
            let bare = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id) + ".json"
            store.submit(DebugSessionCapture(options: sessionsOnly, record: record, samples: []))
            store.flush()
            let raw = jsonObject(store.directory, bare)
            expect(Set(raw.keys) == ["schemaVersion", "id", "startedAt", "build", "mode", "outcome", "capsLock"])
            expect((raw["build"] as? [String: Any]).map { Set($0.keys) } == ["version", "build"])
            expect(raw["outcome"] as? String == "start_failed")
            expect(decodeRecord(store.directory, bare) == record)

            record.id = UUID()
            record.decoding = .init(stats: Qwen3DecodingStats(), detectedLanguage: nil, processingSeconds: 0)
            let silent = DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id) + ".json"
            store.submit(DebugSessionCapture(options: sessionsOnly, record: record, samples: [0]))
            store.flush()
            let second = jsonObject(store.directory, silent)
            expect((second["decoding"] as? [String: Any]).map { Set($0.keys) }
                == ["chunks", "promptTok", "genTok", "maxTok", "perChunk", "processingSeconds"])
            expect((second["audio"] as? [String: Any]).map { Set($0.keys) }
                == ["sampleRate", "sampleCount", "durationSeconds", "rms", "peak", "clippedSamples"])
        }
    }

    /// Both keys are optional, so records from before live typing still decode.
    private static func checkLiveTypingKeys() {
        withStore { store, _ in
            func write(_ record: DebugSessionRecord) -> String {
                store.submit(DebugSessionCapture(options: sessionsOnly, record: record, samples: []))
                store.flush()
                return DebugSessionStore.fileStem(startedAt: record.startedAt, id: record.id) + ".json"
            }

            var live = makeRecord()
            live.deliveryMode = .continual
            live.liveTyping = .init(
                segments: 7, deliveredSegments: 5, undeliveredCharacters: 42,
                windowSwitchPauses: 2, pasteFailurePauses: 1, clipboardTaken: true
            )
            let liveName = write(live)
            expect(decodeRecord(store.directory, liveName) == live)
            let raw = jsonObject(store.directory, liveName)
            expect(raw["deliveryMode"] as? String == "continual")
            let counts = raw["liveTyping"] as? [String: Any]
            expect(counts.map { Set($0.keys) } == [
                "segments", "deliveredSegments", "undeliveredCharacters",
                "windowSwitchPauses", "pasteFailurePauses", "clipboardTaken",
            ])
            expect(counts?["segments"] as? Int == 7)
            expect(counts?["deliveredSegments"] as? Int == 5)
            expect(counts?["undeliveredCharacters"] as? Int == 42)
            expect(counts?["windowSwitchPauses"] as? Int == 2)
            expect(counts?["pasteFailurePauses"] as? Int == 1)
            expect(counts?["clipboardTaken"] as? Bool == true)

            // Pasting at the end names its mode but has no live counts.
            var batch = makeRecord()
            batch.deliveryMode = .pasteAtEnd
            let batchName = write(batch)
            expect(decodeRecord(store.directory, batchName) == batch)
            expect(jsonObject(store.directory, batchName)["deliveryMode"] as? String == "pasteAtEnd")
            expect(!jsonObject(store.directory, batchName).keys.contains("liveTyping"))

            let old = makeRecord()
            let oldName = write(old)
            let oldKeys = jsonObject(store.directory, oldName).keys
            expect(!oldKeys.contains("deliveryMode") && !oldKeys.contains("liveTyping"))
            let decoded = decodeRecord(store.directory, oldName)
            expect(decoded.deliveryMode == nil && decoded.liveTyping == nil)
            expect(decoded == old)
        }
    }

    // MARK: Backlog and logging

    private static func checkBacklogDrop() {
        withStore(limits: .init(pending: 0)) { store, log in
            store.submit(DebugSessionCapture(options: both, record: makeRecord(), samples: [0.1]))
            expect(log.messages == ["debug capture dropped reason=backlog"])
            store.flush()
            expect(!exists(store.directory))
        }

        // Hold the writer inside its first log call, so the queue is full for exactly as long as needed.
        let writerBlocked = DispatchSemaphore(value: 0)
        let releaseWriter = DispatchSemaphore(value: 0)
        let isFirstSave = OSAllocatedUnfairLock(initialState: true)
        let hold: @Sendable (String) -> Void = { message in
            guard message.hasPrefix("debug capture saved") else { return }
            let first = isFirstSave.withLock { value in
                defer { value = false }
                return value
            }
            guard first else { return }
            writerBlocked.signal()
            releaseWriter.wait()
        }
        withStore(limits: .init(pending: 2), onLog: hold) { store, log in
            let records = (0..<5).map { makeRecord(startedAt: baseDate.addingTimeInterval(Double($0))) }
            func submit(_ index: Int) {
                store.submit(DebugSessionCapture(options: sessionsOnly, record: records[index], samples: []))
            }
            func drops() -> Int { log.messages.filter { $0 == "debug capture dropped reason=backlog" }.count }

            submit(0)
            writerBlocked.wait()
            submit(1)
            expect(drops() == 0)
            submit(2)
            expect(drops() == 1)
            releaseWriter.signal()
            store.flush()

            // Both slots must be free again.
            submit(3)
            store.flush()
            submit(4)
            store.flush()
            expect(drops() == 1)
            expect(names(in: store.directory) == [0, 1, 3, 4].map {
                DebugSessionStore.fileStem(startedAt: records[$0].startedAt, id: records[$0].id) + ".json"
            })
        }
    }

    private static func checkLogPrivacy() {
        let canaries = ["canary-raw-7f3a", "canary-processed-91bc", "canary-pasted-e25d"]
        func capture(_ offset: Int, stopToPasteMs: Double? = nil) -> DebugSessionCapture {
            var record = makeRecord(startedAt: baseDate.addingTimeInterval(Double(offset)))
            record.rawTranscript = canaries[0]
            record.processedTranscript = canaries[1]
            record.pastedText = canaries[2]
            record.stopToPasteMs = stopToPasteMs
            return DebugSessionCapture(options: both, record: record, samples: [0.1])
        }
        func expectClean(_ log: LogSink, outcome: String) {
            expect(!log.messages.isEmpty)
            expect(log.messages.allSatisfy { $0.hasPrefix("debug capture \(outcome)") })
            expect(log.messages.allSatisfy { message in !canaries.contains { message.contains($0) } })
        }

        withStore { store, log in
            store.submit(capture(0))
            store.flush()
            expectClean(log, outcome: "saved")
            // The canaries did reach the writer, so their absence from the log means something.
            let json = names(in: store.directory).first { $0.hasSuffix(".json") }!
            let text = String(decoding: contents(store.directory, json), as: UTF8.self)
            expect(canaries.allSatisfy { text.contains($0) })
        }
        withStore { store, log in
            store.submit(capture(0, stopToPasteMs: .infinity)) // Encoding fails.
            store.flush()
            expectClean(log, outcome: "failed")
        }
        withStore { store, log in
            makeDirectory(store.directory.deletingLastPathComponent())
            expect(symlink("/nonexistent", store.directory.path) == 0)
            store.submit(capture(0))
            store.flush()
            expectClean(log, outcome: "failed")
        }
        withStore(limits: .init(pending: 0)) { store, log in
            store.submit(capture(0))
            expectClean(log, outcome: "dropped")
        }
        // Audio alone must not leave transcripts anywhere on disk.
        withStore { store, _ in
            store.submit(DebugSessionCapture(options: audioOnly, record: capture(0).record, samples: [0.1]))
            store.flush()
            for name in names(in: store.directory) {
                let data = contents(store.directory, name)
                expect(canaries.allSatisfy { data.range(of: Data($0.utf8)) == nil })
            }
        }
    }

    // MARK: Support

    private final class LogSink: Sendable {
        private let storage = OSAllocatedUnfairLock(initialState: [String]())
        var messages: [String] { storage.withLock { $0 } }
        func append(_ message: String) { storage.withLock { $0.append(message) } }
    }

    private static let sessionsOnly = DebugCaptureOptions(sessions: true, audio: false)
    private static let audioOnly = DebugCaptureOptions(sessions: false, audio: true)
    private static let both = DebugCaptureOptions(sessions: true, audio: true)
    private static let baseDate = Date(timeIntervalSince1970: 1_798_827_330)
    private static let testBuild = BuildMetadata(version: "1.2.3", build: "45", gitSHA: "0123456789ab", gitDirty: true)

    private static func makeRecord(startedAt: Date = baseDate, capsLock: Bool = false) -> DebugSessionRecord {
        DebugSessionRecord(
            startedAt: startedAt, build: testBuild, mode: .bilingual, outcome: .pasted, capsLock: capsLock
        )
    }

    /// The suite is a path in a temporary directory: a named one leaves an empty plist in Preferences.
    private static func withDefaults(_ body: (UserDefaults) -> Void) {
        withTemporaryRoot { root in
            makeDirectory(root)
            let suiteName = root.appendingPathComponent("defaults").path
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            body(defaults)
        }
    }

    private static func withTemporaryRoot(_ body: (URL) -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("saytype-capture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        body(root)
    }

    /// The capture directory is two levels below the temporary root and does not exist yet.
    private static func withStore(
        limits: DebugSessionStore.Limits = .init(),
        onLog: @escaping @Sendable (String) -> Void = { _ in },
        _ body: (DebugSessionStore, LogSink) -> Void
    ) {
        withTemporaryRoot { root in
            let log = LogSink()
            let store = DebugSessionStore(
                directory: root.appendingPathComponent("logs/sessions", isDirectory: true),
                limits: limits, queueLabel: "com.saytype.checks.debugcapture"
            ) { message in
                log.append(message)
                onLog(message)
            }
            body(store, log)
            store.flush()
        }
    }

    private static func makeDirectory(_ url: URL) {
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Permission bits without following symlinks; `nil` when missing or not of the given type.
    private static func mode(of url: URL, type: mode_t? = nil) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        if let type, info.st_mode & S_IFMT != type { return nil }
        return info.st_mode & 0o777
    }

    private static func names(in directory: URL) -> [String] {
        try! FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private static func contents(_ directory: URL, _ name: String) -> Data {
        try! Data(contentsOf: directory.appendingPathComponent(name))
    }

    private static func jsonObject(_ directory: URL, _ name: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: contents(directory, name)) as! [String: Any]
    }

    private static func decodeRecord(_ directory: URL, _ name: String) -> DebugSessionRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        return try! decoder.decode(DebugSessionRecord.self, from: contents(directory, name))
    }

    private static func decodePCM(_ wav: Data) -> [Int16] {
        let payload = [UInt8](wav.dropFirst(PCM16WAV.headerByteCount))
        return stride(from: 0, to: payload.count, by: 2).map {
            Int16(bitPattern: UInt16(payload[$0]) | UInt16(payload[$0 + 1]) << 8)
        }
    }
}
