import Foundation

/// Developer-only capture switches, read from the app's own defaults domain. Both default to off.
public struct DebugCaptureOptions: Equatable, Sendable {
    public static let sessionsKey = "debugCaptureSessions"
    public static let audioKey = "debugCaptureAudio"

    public let sessions: Bool
    public let audio: Bool

    public init(sessions: Bool, audio: Bool) {
        self.sessions = sessions
        self.audio = audio
    }

    public var isEnabled: Bool { sessions || audio }

    public static func current(in defaults: UserDefaults = .standard) -> DebugCaptureOptions {
        DebugCaptureOptions(
            sessions: defaults.bool(forKey: sessionsKey),
            audio: defaults.bool(forKey: audioKey)
        )
    }
}

/// One dictation as written to `session-*.json`. Keys that do not apply are omitted.
public struct DebugSessionRecord: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case pasted
        case empty
        case startFailed = "start_failed"
        case interrupted
        case transcriptionFailed = "transcription_failed"
        case pasteFailed = "paste_failed"
    }

    public struct Microphone: Codable, Equatable, Sendable {
        public var name: String
        public var transport: String
        public var isDefault: Bool
        public var channels: UInt32

        public init(_ input: AudioInputCandidate) {
            name = input.name
            transport = input.transport.rawValue
            isDefault = input.isDefault
            channels = input.inputChannelCount
        }
    }

    public struct Audio: Codable, Equatable, Sendable {
        public var sampleRate: Int
        public var sampleCount: Int
        public var durationSeconds: Double
        /// `rms` and `peak` ignore non-finite samples.
        public var rms: Double
        public var peak: Double
        /// Samples outside [-1, 1] or non-finite, which PCM16 cannot represent.
        public var clippedSamples: Int
        /// Sibling WAV name. The smaller audio ring may already have pruned the file.
        public var file: String?

        public init(
            sampleRate: Int, sampleCount: Int, durationSeconds: Double,
            rms: Double, peak: Double, clippedSamples: Int, file: String? = nil
        ) {
            self.sampleRate = sampleRate
            self.sampleCount = sampleCount
            self.durationSeconds = durationSeconds
            self.rms = rms
            self.peak = peak
            self.clippedSamples = clippedSamples
            self.file = file
        }
    }

    public struct Decoding: Codable, Equatable, Sendable {
        public var chunks: Int
        public var promptTok: Int
        public var genTok: Int
        public var maxTok: Int
        public var stopReason: Qwen3StopReason?
        public var perChunk: [Qwen3ChunkDecodingStats]
        public var detectedLanguage: String?
        public var processingSeconds: Double

        public init(stats: Qwen3DecodingStats, detectedLanguage: String?, processingSeconds: Double) {
            chunks = stats.chunks
            promptTok = stats.promptTokens
            genTok = stats.generatedTokens
            maxTok = stats.maxTokens
            stopReason = stats.stopReason
            perChunk = stats.perChunk
            self.detectedLanguage = detectedLanguage
            self.processingSeconds = processingSeconds
        }
    }

    /// Counts for a `.continual` dictation. Never contains text.
    public struct LiveTyping: Codable, Equatable, Sendable {
        /// Phrases the engine released, including the tail returned by `stop`.
        public var segments: Int
        /// Phrases that were sent to the target app.
        public var deliveredSegments: Int
        /// Characters recognized but never typed.
        public var undeliveredCharacters: Int
        public var windowSwitchPauses: Int
        public var pasteFailurePauses: Int
        /// The user's copy ended live typing.
        public var clipboardTaken: Bool

        public init(
            segments: Int = 0, deliveredSegments: Int = 0, undeliveredCharacters: Int = 0,
            windowSwitchPauses: Int = 0, pasteFailurePauses: Int = 0, clipboardTaken: Bool = false
        ) {
            self.segments = segments
            self.deliveredSegments = deliveredSegments
            self.undeliveredCharacters = undeliveredCharacters
            self.windowSwitchPauses = windowSwitchPauses
            self.pasteFailurePauses = pasteFailurePauses
            self.clipboardTaken = clipboardTaken
        }
    }

    public static let currentSchemaVersion = 1

    public var schemaVersion = DebugSessionRecord.currentSchemaVersion
    public var id: UUID
    public var startedAt: Date
    public var build: BuildMetadata
    public var mode: DictationMode
    public var outcome: Outcome
    public var failureReason: String?
    public var microphone: Microphone?
    /// Computed from the samples by `DebugSessionStore`; any value set by the caller is replaced.
    public var audio: Audio?
    public var decoding: Decoding?
    public var capsLock: Bool
    /// Absent in records written before live typing existed.
    public var deliveryMode: DictationDeliveryMode?
    public var liveTyping: LiveTyping?
    public var stopToPasteMs: Double?
    public var rawTranscript: String?
    public var processedTranscript: String?
    public var pastedText: String?

    public init(
        id: UUID = UUID(), startedAt: Date, build: BuildMetadata, mode: DictationMode,
        outcome: Outcome, capsLock: Bool = false
    ) {
        self.id = id
        self.startedAt = startedAt
        self.build = build
        self.mode = mode
        self.outcome = outcome
        self.capsLock = capsLock
    }
}

/// Everything the background writer needs. `samples` shares the recorder's buffer; nothing copies it.
public struct DebugSessionCapture: Sendable {
    public let options: DebugCaptureOptions
    public var record: DebugSessionRecord
    public var samples: [Float]

    public init(options: DebugCaptureOptions, record: DebugSessionRecord, samples: [Float]) {
        self.options = options
        self.record = record
        self.samples = samples
    }
}
