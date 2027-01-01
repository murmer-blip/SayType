import AppKit
import SayTypeCore

/// The app that was frontmost when dictation started.
@MainActor
final class TypingTarget {
    private var processID: pid_t?
    private let frontmostProcessID: @MainActor () -> pid_t?

    init(processID: pid_t?, frontmostProcessID: @escaping @MainActor () -> pid_t?) {
        self.processID = processID
        self.frontmostProcessID = frontmostProcessID
    }

    var isFrontmost: Bool {
        guard let frontmost = frontmostProcessID() else { return false }
        // Nothing was frontmost at the start, which happens briefly after an app quits.
        if processID == nil { processID = frontmost }
        return frontmost == processID
    }
}

/// Types one `.continual` dictation. Owns the only queue between the engine and the emitter,
/// so phrases committed while recording and the tail returned by `stop` can never swap places.
@MainActor
final class LiveTypingSession {
    typealias EmitterFactory = @MainActor (
        _ isTargetActive: @escaping @MainActor () -> Bool,
        _ awaitPriorRestore: @escaping @MainActor () async -> Void
    ) -> StreamingTextEmitter

    enum Completion: Equatable, Sendable {
        case delivered
        case undelivered(LiveTypingPauseReason)
    }

    private(set) var pauseReason: LiveTypingPauseReason?
    /// Exactly what the target app was sent, after Caps Lock.
    private(set) var deliveredText = ""
    private(set) var lastDeliveredAt: ContinuousClock.Instant?

    private let target: TypingTarget
    private let capsLock: Bool
    private let emitter: StreamingTextEmitter
    private let notificationCenter: NotificationCenter
    private let onPauseChanged: @MainActor (LiveTypingPauseReason?) -> Void
    private let promptForAccessibility: @MainActor () -> Void

    /// Recognized text in order. A phrase leaves only after the target app was sent it.
    private var outbox: [String] = []
    private var pump: Task<Void, Never>?
    private var activationObserver: (any NSObjectProtocol)?
    private var promptedForAccessibility = false
    private var counts = DebugSessionRecord.LiveTyping()

    init(
        target: TypingTarget,
        capsLock: Bool,
        notificationCenter: NotificationCenter,
        makeEmitter: EmitterFactory,
        awaitPriorRestore: @escaping @MainActor () async -> Void,
        promptForAccessibility: @escaping @MainActor () -> Void,
        onPauseChanged: @escaping @MainActor (LiveTypingPauseReason?) -> Void
    ) {
        self.target = target
        self.capsLock = capsLock
        self.notificationCenter = notificationCenter
        self.promptForAccessibility = promptForAccessibility
        self.onPauseChanged = onPauseChanged
        emitter = makeEmitter({ target.isFrontmost }, awaitPriorRestore)
        activationObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.frontmostAppChanged() }
        }
    }

    isolated deinit {
        stopObserving()
    }

    /// Counts only, for developer capture.
    var summary: DebugSessionRecord.LiveTyping {
        var summary = counts
        summary.undeliveredCharacters = outbox.reduce(0) { $0 + $1.count }
        return summary
    }

    /// Queues recognized text. Call order is typing order.
    func commit(_ text: String) {
        guard emitter.acceptsText, !text.isEmpty else { return }
        counts.segments += 1
        outbox.append(TranscriptCapitalization.applyingCapsLock(to: text, enabled: capsLock))
        if pauseReason == .pasteFailed { setPauseReason(nil) }
        pumpIfNeeded()
    }

    /// Types everything left, ending with `tail`, then closes. Returns as soon as the text is
    /// typed or refused; the clipboard is restored in the background.
    func finish(tail: String) async -> Completion {
        commit(tail)
        // One last look: the user may have returned, or Accessibility may have been granted.
        retryIfPossible()
        while let pump { await pump.value }
        let completion: Completion = outbox.isEmpty ? .delivered : .undelivered(pauseReason ?? .pasteFailed)
        close(dropQueued: false)
        return completion
    }

    /// Stops typing at once. Text already typed stays; queued text is dropped.
    func cancel() {
        close(dropQueued: true)
    }

    /// See `StreamingTextEmitter`. Quit is deferred while this is true.
    var isPasteActive: Bool { emitter.isPasteActive }

    /// True from `finish` or `cancel` until the user's clipboard is back.
    var isRestorePending: Bool { emitter.isRestorePending }

    /// Returns once the user's clipboard is back, or at once while the dictation is still running.
    func awaitPendingRestore() async {
        await emitter.awaitPendingRestore()
    }

    private func close(dropQueued: Bool) {
        stopObserving()
        emitter.close(dropQueued: dropQueued)
    }

    private func stopObserving() {
        if let activationObserver { notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private func frontmostAppChanged() {
        guard emitter.acceptsText else { return }
        if target.isFrontmost {
            retryIfPossible()
        } else if pauseReason == nil {
            pause(.windowSwitched)
        }
    }

    private func retryIfPossible() {
        switch pauseReason {
        case nil:
            break
        case .clipboardChanged:
            return
        case .windowSwitched, .pasteFailed:
            guard target.isFrontmost else { return }
            setPauseReason(nil)
        }
        pumpIfNeeded()
    }

    private func pumpIfNeeded() {
        guard pump == nil, pauseReason == nil, emitter.acceptsText, !outbox.isEmpty else { return }
        pump = Task { @MainActor in await drainOutbox() }
    }

    private func drainOutbox() async {
        defer { pump = nil }
        while pauseReason == nil, emitter.acceptsText, let next = outbox.first {
            switch await emitter.emit(next) {
            case .delivered:
                outbox.removeFirst()
                deliveredText += next
                lastDeliveredAt = .now
                counts.deliveredSegments += 1
            case .skippedEmpty:
                outbox.removeFirst()
            case .targetInactive:
                // The user may already be back, and that notification found nothing to resume.
                if !target.isFrontmost { pause(.windowSwitched) }
            case .clipboardOwnershipLost:
                pause(.clipboardChanged)
            case .failed(let error):
                pause(.pasteFailed)
                AppLog.write("live typing paste failed: \(error.localizedDescription)")
                if error == .accessibilityRequired, !promptedForAccessibility {
                    promptedForAccessibility = true
                    promptForAccessibility()
                }
            case .sessionClosed, .heldBehindFailure:
                return
            }
        }
    }

    private func pause(_ reason: LiveTypingPauseReason) {
        // A focus pause can arrive first. The user's copy is permanent, so it replaces it.
        guard pauseReason != reason, pauseReason != .clipboardChanged else { return }
        switch reason {
        case .windowSwitched: counts.windowSwitchPauses += 1
        case .clipboardChanged: counts.clipboardTaken = true
        case .pasteFailed: counts.pasteFailurePauses += 1
        }
        setPauseReason(reason)
    }

    private func setPauseReason(_ reason: LiveTypingPauseReason?) {
        guard pauseReason != reason else { return }
        pauseReason = reason
        AppLog.write("live typing \(reason.map { "paused reason=\($0)" } ?? "resumed") queued=\(outbox.count)")
        onPauseChanged(reason)
    }
}
