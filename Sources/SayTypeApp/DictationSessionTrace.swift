import Foundation
import SayTypeCore

/// Collects one dictation for opt-in developer capture. `nil` whenever capture is off, so every
/// `trace?.x = y` on the dictation path is a single nil check and `y` is never evaluated.
@MainActor
final class DictationSessionTrace {
    let options: DebugCaptureOptions
    private let id = UUID()
    private let startedAt = Date()
    private let mode: DictationMode
    let deliveryMode: DictationDeliveryMode

    var microphone: AudioInputCandidate?
    /// Shares the recorder's buffer. Assigned once and never mutated, so no copy is ever made.
    var samples: [Float] = []
    var decoding: DebugSessionRecord.Decoding?
    var rawTranscript: String?
    var processedTranscript: String?
    var capsLock = false
    /// Set once by the coordinator, when a `.continual` dictation ends.
    var liveTyping: DebugSessionRecord.LiveTyping?

    static func begin(
        mode: DictationMode,
        deliveryMode: DictationDeliveryMode = .pasteAtEnd,
        defaults: UserDefaults
    ) -> DictationSessionTrace? {
        let options = DebugCaptureOptions.current(in: defaults)
        guard options.isEnabled else { return nil }
        AppLog.write("debug capture active sessions=\(options.sessions) audio=\(options.audio)")
        return DictationSessionTrace(options: options, mode: mode, deliveryMode: deliveryMode)
    }

    private init(options: DebugCaptureOptions, mode: DictationMode, deliveryMode: DictationDeliveryMode) {
        self.options = options
        self.mode = mode
        self.deliveryMode = deliveryMode
    }

    /// Whether live typing must keep its own copy of the audio. Recognition discards what it has
    /// used, and a whole-session copy is worth its memory only when a WAV was asked for.
    var keepsLiveAudio: Bool { deliveryMode == .continual && options.audio }

    /// Adds one live phrase, so an interrupted dictation still records what it recognized.
    func appendRaw(_ text: String, separator: String = "") {
        rawTranscript = rawTranscript.map { $0 + separator + text } ?? text
    }

    func appendProcessed(_ text: String) {
        processedTranscript = (processedTranscript ?? "") + text
    }

    func makeCapture(
        outcome: DebugSessionRecord.Outcome,
        failureReason: String? = nil,
        pastedText: String? = nil,
        stopToPasteMs: Double? = nil
    ) -> DebugSessionCapture {
        var record = DebugSessionRecord(
            id: id, startedAt: startedAt, build: .current, mode: mode, outcome: outcome, capsLock: capsLock
        )
        record.failureReason = failureReason
        record.microphone = microphone.map(DebugSessionRecord.Microphone.init)
        record.decoding = decoding
        record.deliveryMode = deliveryMode
        record.liveTyping = liveTyping
        record.stopToPasteMs = stopToPasteMs
        record.rawTranscript = rawTranscript
        record.processedTranscript = processedTranscript
        record.pastedText = pastedText
        return DebugSessionCapture(options: options, record: record, samples: samples)
    }
}
