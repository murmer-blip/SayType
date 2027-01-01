import AppKit
import CoreGraphics
import SayTypeCore
#if SAYTYPE_MLX
import SayTypeQwenASR
#endif

@MainActor
final class DictationCoordinator {
    /// Everything that belongs to one dictation. Callbacks compare `id`, so a late one from an
    /// earlier dictation is ignored.
    private struct Session {
        let id: UInt64
        let engine: any DictationEngine
        let capsLock: Bool
        let trace: DictationSessionTrace?
        /// nil in `.pasteAtEnd`.
        let liveTyping: LiveTypingSession?
    }

    /// Read synchronously when the user starts, before any permission prompt can change it.
    private struct StartConditions {
        let targetProcessID: pid_t?
        let capsLock: Bool
        let deliveryMode: DictationDeliveryMode
    }

    var onWillStartRecording: (() -> Void)?
    var onModeChanged: ((DictationMode) -> Void)?
    var onPillStateChanged: ((RecordingPillState) -> Void)?
    /// Replaces the status text while live typing is paused; nil removes it.
    var onStatusNoticeChanged: ((String?) -> Void)?

    private let nativeService: NativeDictationService
    private let bilingualService: (any DictationEngine)?
    private let pasteService: PasteService
    private let requestMicrophoneAccess: @MainActor () async throws -> Void
    private let makeDebugStore: @MainActor () -> DebugSessionStore
    private let isBilingualModelInstalled: () -> Bool
    private let defaults: UserDefaults
    private let makeEmitter: LiveTypingSession.EmitterFactory
    private let frontmostProcessID: @MainActor () -> pid_t?
    private let workspaceNotifications: NotificationCenter
    private let stateChanged: (SayTypeState) -> Void

    private var state: SayTypeState = .idle
    private var resetTask: Task<Void, Never>?
    private var pendingCancelTask: Task<Void, Never>?
    /// The dictation being started or recorded. Cleared before anything is awaited on stop.
    private var session: Session?
    private var lastSessionID: UInt64 = 0
    /// Kept until the clipboard is back, so the next paste can wait for it.
    private var latestLiveTyping: LiveTypingSession?
    private var pillState = RecordingPillState.hidden
    /// Ends live typing after a Quit. No dictation can start while it runs.
    private var terminationTask: Task<Void, Never>?
    private var terminationReply: (@MainActor () -> Void)?
    private var pendingModeAfterIdle: DictationMode?
    /// Created by the first captured dictation, so it never exists while capture is off.
    private lazy var debugStore = makeDebugStore()

    private(set) var currentMode: DictationMode

    var isBusy: Bool {
        state.isBusy
    }

    /// The saved preference. A running dictation keeps the value it started with.
    var deliveryMode: DictationDeliveryMode {
        DictationDeliveryModePreferences.current(in: defaults)
    }

    var requiresSpeechAuthorization: Bool {
        activeEngine.requiresSpeechAuthorization
    }

    init(
        nativeService: NativeDictationService = NativeDictationService(),
        bilingualService: (any DictationEngine)? = nil,
        isBilingualModelInstalled: @escaping () -> Bool = { false },
        defaults: UserDefaults = .standard,
        pasteService: PasteService = PasteService(),
        requestMicrophoneAccess: @escaping @MainActor () async throws -> Void = {
            try await PermissionPrompter.requestMicrophoneAccess()
        },
        makeDebugStore: @escaping @MainActor () -> DebugSessionStore = {
            DebugSessionStore(log: { AppLog.write($0) })
        },
        makeEmitter: @escaping LiveTypingSession.EmitterFactory = {
            StreamingTextEmitter(isTargetActive: $0, awaitPriorRestore: $1)
        },
        frontmostProcessID: @escaping @MainActor () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        stateChanged: @escaping (SayTypeState) -> Void
    ) {
        self.nativeService = nativeService
        self.bilingualService = bilingualService
        self.isBilingualModelInstalled = isBilingualModelInstalled
        self.defaults = defaults
        self.pasteService = pasteService
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.makeDebugStore = makeDebugStore
        self.makeEmitter = makeEmitter
        self.frontmostProcessID = frontmostProcessID
        self.workspaceNotifications = workspaceNotifications
        self.stateChanged = stateChanged

        let savedMode = DictationModePreferences.current(in: defaults)
        if savedMode == .bilingual && bilingualService != nil && isBilingualModelInstalled() {
            self.currentMode = .bilingual
        } else {
            self.currentMode = .appleFollowKeyboard
            if savedMode != .appleFollowKeyboard {
                DictationModePreferences.set(.appleFollowKeyboard, in: defaults)
                AppLog.write("dictation mode fallback to appleFollowKeyboard (bilingual unavailable)")
            }
        }

        publish(.idle)
    }

    @discardableResult
    func setMode(_ targetMode: DictationMode) -> Bool {
        guard canActivate(targetMode) else {
            return false
        }

        if state.isBusy {
            if targetMode == currentMode {
                pendingModeAfterIdle = nil
            } else {
                pendingModeAfterIdle = targetMode
                AppLog.write("dictation mode switch deferred until idle target=\(targetMode.rawValue)")
            }
            return true
        }

        pendingModeAfterIdle = nil
        applyModeChange(to: targetMode)
        return true
    }

    /// Returns false, changing nothing, while a dictation is running.
    @discardableResult
    func setDeliveryMode(_ mode: DictationDeliveryMode) -> Bool {
        guard !state.isBusy else { return false }
        DictationDeliveryModePreferences.set(mode, in: defaults)
        AppLog.write("delivery mode switched to \(mode.rawValue)")
        return true
    }

    func fallbackToAppleIfBilingualModelMissing() {
        guard currentMode == .bilingual, !isBilingualModelInstalled() else { return }
        AppLog.write("bilingual model missing on disk; falling back to appleFollowKeyboard")
        if state.isBusy {
            pendingModeAfterIdle = .appleFollowKeyboard
        } else {
            applyModeChange(to: .appleFollowKeyboard)
        }
    }

    /// Waits for clipboard restoration, then reports whether a modal alert is safe to show.
    /// After `false`, the state change that ends the current work is the time to ask again.
    func readyForModalAlert() async -> Bool {
        repeat {
            // Returns at once while a live dictation is running, so this never waits for the user.
            await latestLiveTyping?.awaitPendingRestore()
            await pasteService.awaitPendingRestore()
        } while latestLiveTyping?.isRestorePending == true
        // `setFailure` can end the busy state while a paste is still in progress.
        return !isBusy && !pasteService.isPasteActive
            && latestLiveTyping?.isPasteActive != true && terminationTask == nil
    }

    /// Returns false if it is safe to quit now. Otherwise calls only the latest `reply`, once, after
    /// the clipboard is back. The caller then asks again, which also covers a paste that was waiting.
    func deferTerminationIfPasting(_ reply: @escaping @MainActor () -> Void) -> Bool {
        guard terminationTask != nil || latestLiveTyping?.isPasteActive == true else {
            return pasteService.deferTerminationIfNeeded(reply)
        }
        terminationReply = reply
        if terminationTask == nil {
            terminationTask = Task { @MainActor in await endLiveTypingForTermination() }
        }
        return true
    }

    /// Waits only for the clipboard, never for the engine, a decode or the model.
    /// Must not call `readyForModalAlert`, which waits for the same things from outside.
    private func endLiveTypingForTermination() async {
        let interrupted = session
        session = nil
        if let interrupted {
            pendingCancelTask = Task { await interrupted.engine.cancel() }
        }
        let liveTyping = latestLiveTyping
        liveTyping?.cancel()
        await liveTyping?.awaitPendingRestore()

        terminationTask = nil
        if interrupted != nil {
            showPill(.hidden)
            publish(.idle)
        }
        let reply = terminationReply
        terminationReply = nil
        reply?()
    }

    func toggleFromHotKey() {
        AppLog.write("hotkey delivered")
        performToggle(fromHotKey: true)
    }

    func toggle() {
        performToggle(fromHotKey: false)
    }

    func setFailure(_ message: String) {
        // Not about a dictation, so it stays in the menu.
        publish(.failed(message: message), updatesPill: false)
    }

    private var activeEngine: any DictationEngine {
        if currentMode == .bilingual, let bilingualService {
            return bilingualService
        }
        return nativeService
    }

    private func canActivate(_ mode: DictationMode) -> Bool {
        switch mode {
        case .appleFollowKeyboard:
            true
        case .bilingual:
            bilingualService != nil && isBilingualModelInstalled()
        }
    }

    private func applyModeChange(to newMode: DictationMode) {
        guard currentMode != newMode else { return }
        currentMode = newMode
        DictationModePreferences.set(newMode, in: defaults)
        AppLog.write("dictation mode switched to \(newMode.rawValue)")
        onModeChanged?(newMode)
    }

    private func applyPendingModeIfNeeded() {
        guard !state.isBusy, let pendingMode = pendingModeAfterIdle else { return }
        pendingModeAfterIdle = nil
        guard canActivate(pendingMode) else { return }
        applyModeChange(to: pendingMode)
    }

    private func performToggle(fromHotKey: Bool) {
        guard terminationTask == nil else { return }
        switch state.toggleAction(fromHotKey: fromHotKey) {
        case .showHotKeyThenStart:
            publish(.hotkeyReceived)
            beginRecording()
        case .start:
            beginRecording()
        case .stop:
            Task { await stopAndPaste() }
        case .ignore:
            break
        }
    }

    private func beginRecording() {
        let conditions = StartConditions(
            targetProcessID: frontmostProcessID(),
            capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift),
            deliveryMode: deliveryMode
        )
        // The hotkey path already published `.hotkeyReceived`; both show the pill at once.
        if state != .hotkeyReceived { publish(.preparing) }
        onWillStartRecording?()
        AppLog.write("caps lock at recording start enabled=\(conditions.capsLock)")
        Task { await startRecording(conditions) }
    }

    private func startRecording(_ conditions: StartConditions) async {
        resetTask?.cancel()
        if let cancelTask = pendingCancelTask {
            publish(.preparing)
            await cancelTask.value
            if pendingCancelTask == cancelTask {
                pendingCancelTask = nil
            }
        }

        if currentMode == .bilingual && !isBilingualModelInstalled() {
            AppLog.write("start recording aborted: bilingual model missing on disk")
            applyModeChange(to: .appleFollowKeyboard)
            publish(.failed(message: "Bilingual model files are missing. Download it again from the menu."))
            return
        }

        // `setFailure` can end the busy state without ending the dictation. Close it first, or its
        // text would be captured as the user's clipboard.
        if let stale = self.session {
            self.session = nil
            stale.liveTyping?.cancel()
            await stale.engine.cancel()
        }
        // Quit can arrive during the waits above.
        guard terminationTask == nil else {
            publish(.idle)
            return
        }

        let session = makeSession(conditions)
        let engine = session.engine
        self.session = session
        do {
            AppLog.write(
                "start recording requested mode=\(currentMode.rawValue) delivery=\(conditions.deliveryMode.rawValue)"
            )
            publish(.preparing)
            if engine.requiresSpeechAuthorization {
                try await PermissionPrompter.requestSpeechAuthorization()
                AppLog.write("speech permission ok")
            }
            try await requestMicrophoneAccess()
            AppLog.write("microphone permission ok")
            try await engine.start(
                deliveryMode: conditions.deliveryMode,
                trace: session.trace,
                onCommit: { [weak liveTyping = session.liveTyping] text in
                    liveTyping?.commit(text)
                },
                partial: { [weak self, id = session.id] text in
                    guard let self, self.session?.id == id, case .recording = self.state else { return }
                    self.publish(self.state.updatingPartialText(text))
                },
                onAudioLevel: { [weak self, id = session.id] level in
                    guard let self, self.session?.id == id else { return }
                    self.showPill(self.pillState.updatingLevel(level))
                },
                onError: { [weak self, id = session.id] error in
                    self?.handleRuntimeRecordingFailure(error, sessionID: id)
                }
            )
            guard self.session?.id == session.id else {
                // Quit ended this dictation while it was starting.
                await engine.cancel()
                return
            }
            AppLog.write("recording started mode=\(currentMode.rawValue)")
            publish(.recording(partialText: "", isLiveTypingPaused: session.liveTyping?.pauseReason != nil))
        } catch {
            self.session = nil
            logError("start recording failed", error: error)
            session.liveTyping?.cancel()
            recordLiveTyping(of: session)
            await engine.cancel()
            publish(.failed(message: friendly(error)))
            submit(session.trace, outcome: .startFailed, error: error)
        }
    }

    private func makeSession(_ conditions: StartConditions) -> Session {
        lastSessionID &+= 1
        let id = lastSessionID
        let trace = DictationSessionTrace.begin(
            mode: currentMode, deliveryMode: conditions.deliveryMode, defaults: defaults
        )
        trace?.capsLock = conditions.capsLock

        var liveTyping: LiveTypingSession?
        if conditions.deliveryMode == .continual {
            let previous = latestLiveTyping
            liveTyping = LiveTypingSession(
                target: TypingTarget(
                    processID: conditions.targetProcessID,
                    frontmostProcessID: frontmostProcessID
                ),
                capsLock: conditions.capsLock,
                notificationCenter: workspaceNotifications,
                makeEmitter: makeEmitter,
                awaitPriorRestore: { [pasteService] in
                    await pasteService.awaitPendingRestore()
                    await previous?.awaitPendingRestore()
                },
                promptForAccessibility: { PermissionPrompter.promptForAccessibility() },
                onPauseChanged: { [weak self] _ in
                    guard let self, self.session?.id == id, case .recording = self.state else { return }
                    self.publish(
                        self.state.updatingLiveTypingPaused(self.session?.liveTyping?.pauseReason != nil)
                    )
                }
            )
            latestLiveTyping = liveTyping
        }
        return Session(
            id: id, engine: activeEngine, capsLock: conditions.capsLock, trace: trace, liveTyping: liveTyping
        )
    }

    private func handleRuntimeRecordingFailure(_ error: Error, sessionID: UInt64) {
        guard case .recording = state, let session, session.id == sessionID else { return }
        self.session = nil
        logError("recording interrupted", error: error)
        let liveTyping = session.liveTyping
        liveTyping?.cancel()
        recordLiveTyping(of: session)
        pendingCancelTask = Task { await session.engine.cancel() }

        let typedText = liveTyping?.deliveredText ?? ""
        publish(.failed(message: typedText.isEmpty ? friendly(error) : "Dictation ended early. \(friendly(error))"))
        submit(session.trace, outcome: .interrupted, error: error, pastedText: typedText.isEmpty ? nil : typedText)
    }

    private func stopAndPaste() async {
        guard case .recording = state, let session else { return }
        let stopRequestedAt = ContinuousClock.now
        // Taken before the first await, so a later dictation can never be mixed into this one.
        self.session = nil
        AppLog.write("stop recording requested mode=\(currentMode.rawValue)")
        let partial = session.engine.currentText
        publish(.transcribing(partialText: partial))
        let onLoadingModel: (Bool) -> Void = { [weak self] isLoadingModel in
            guard let self else { return }
            switch self.state {
            case .transcribing, .loadingModel:
                self.publish(isLoadingModel ? .loadingModel : .transcribing(partialText: partial))
            default:
                break
            }
        }
        if let liveTyping = session.liveTyping {
            await finishLiveTyping(liveTyping, session, stopRequestedAt, onLoadingModel)
        } else {
            await pasteTranscript(session, stopRequestedAt, onLoadingModel)
        }
    }

    /// `.pasteAtEnd`: one paste of the whole transcript into whichever app is frontmost.
    private func pasteTranscript(
        _ session: Session,
        _ stopRequestedAt: ContinuousClock.Instant,
        _ onLoadingModel: @escaping (Bool) -> Void
    ) async {
        let trace = session.trace
        var failureOutcome = DebugSessionRecord.Outcome.transcriptionFailed
        do {
            let transcript = try await session.engine.stop(onLoadingModel: onLoadingModel)
            let text = TranscriptCapitalization.applyingCapsLock(to: transcript, enabled: session.capsLock)
            AppLog.write("transcription finished chars=\(text.count)")
            guard !text.isEmpty else {
                publish(.finished(text: ""))
                scheduleReset()
                submit(trace, outcome: .empty)
                return
            }
            failureOutcome = .pasteFailed
            publish(.pasting(text: text))
            // An earlier live dictation may still be restoring the user's clipboard.
            await latestLiveTyping?.awaitPendingRestore()
            try await pasteService.copyAndPaste(text)
            let stopToPasteMs = (ContinuousClock.now - stopRequestedAt) / .milliseconds(1)
            AppLog.write("paste posted chars=\(text.count) stopToPasteMs=\(Int(stopToPasteMs))")
            publish(.finished(text: text))
            scheduleReset()
            submit(trace, outcome: .pasted, pastedText: text, stopToPasteMs: stopToPasteMs)
        } catch {
            logError("stop recording failed", error: error)
            await session.engine.cancel()
            publish(.failed(message: friendly(error)))
            submit(trace, outcome: failureOutcome, error: error)
        }
    }

    /// `.continual`: types what is still queued plus the tail, only into the original app.
    private func finishLiveTyping(
        _ liveTyping: LiveTypingSession,
        _ session: Session,
        _ stopRequestedAt: ContinuousClock.Instant,
        _ onLoadingModel: @escaping (Bool) -> Void
    ) async {
        var tail = ""
        var engineError: Error?
        do {
            tail = try await session.engine.stop(onLoadingModel: onLoadingModel)
        } catch {
            // Phrases recognized before the failure are still typed below.
            logError("stop recording failed", error: error)
            engineError = error
            await session.engine.cancel()
        }

        publish(.pasting(text: tail))
        let completion = await liveTyping.finish(tail: tail)
        recordLiveTyping(of: session)

        let typedText = liveTyping.deliveredText
        let pastedText = typedText.isEmpty ? nil : typedText
        // nil when everything was already typed before the user stopped.
        let stopToPasteMs = liveTyping.lastDeliveredAt.flatMap { deliveredAt in
            deliveredAt > stopRequestedAt ? (deliveredAt - stopRequestedAt) / .milliseconds(1) : nil
        }
        let counts = liveTyping.summary
        AppLog.write(
            "live typing finished chars=\(typedText.count) segments=\(counts.segments) delivered=\(counts.deliveredSegments) undeliveredChars=\(counts.undeliveredCharacters) stopToPasteMs=\(stopToPasteMs.map { String(Int($0)) } ?? "none")"
        )

        if let engineError {
            publish(.failed(message: friendly(engineError)))
            submit(session.trace, outcome: .transcriptionFailed, error: engineError, pastedText: pastedText)
            return
        }
        switch completion {
        case .delivered:
            publish(.finished(text: typedText))
            scheduleReset()
            submit(
                session.trace,
                outcome: pastedText == nil ? .empty : .pasted,
                pastedText: pastedText,
                stopToPasteMs: stopToPasteMs
            )
        case .undelivered(let reason):
            publish(.failed(message: reason.stoppedMessage))
            submit(
                session.trace, outcome: .pasteFailed, failureReason: reason.stoppedMessage, pastedText: pastedText
            )
        }
    }

    /// Call once per live dictation, after it finished or was cancelled.
    private func recordLiveTyping(of session: Session) {
        guard let liveTyping = session.liveTyping else { return }
        session.trace?.liveTyping = liveTyping.summary
        Task { [weak self] in
            await liveTyping.awaitPendingRestore()
            guard let self, self.latestLiveTyping === liveTyping else { return }
            self.latestLiveTyping = nil
        }
    }

    /// Hands a finished dictation to the background writer. Called only after the paste or failure.
    private func submit(
        _ trace: DictationSessionTrace?,
        outcome: DebugSessionRecord.Outcome,
        error: Error? = nil,
        failureReason: String? = nil,
        pastedText: String? = nil,
        stopToPasteMs: Double? = nil
    ) {
        guard let trace else { return }
        debugStore.submit(
            trace.makeCapture(
                outcome: outcome,
                failureReason: failureReason ?? error.map(friendly),
                pastedText: pastedText,
                stopToPasteMs: stopToPasteMs
            )
        )
    }

    private func publish(_ newState: SayTypeState, updatesPill: Bool = true) {
        state = newState
        let pauseReason = newState.isLiveTypingPaused ? session?.liveTyping?.pauseReason : nil
        onStatusNoticeChanged?(pauseReason?.statusNotice)
        stateChanged(newState)
        if updatesPill, let pill = pillState(for: newState, pauseReason: pauseReason) { showPill(pill) }
        if !newState.isBusy {
            applyPendingModeIfNeeded()
        }
    }

    /// nil leaves the pill alone: after `.finished` and `.failed` it hides on its own timer.
    private func pillState(for state: SayTypeState, pauseReason: LiveTypingPauseReason?) -> RecordingPillState? {
        switch state {
        case .idle:
            return nil
        case .hotkeyReceived, .preparing:
            return .preparing
        case .recording:
            if let pauseReason { return .paused(reason: pauseReason) }
            // Partial results must not reset the meter.
            if case .listening = pillState { return pillState }
            return .listening(badge: session?.engine.badge ?? "", level: 0)
        case .loadingModel:
            return .loadingModel
        case .transcribing, .pasting:
            return .finishing
        case .finished:
            return .finished
        case .failed(let message):
            return .failed(message: message)
        }
    }

    private func showPill(_ newState: RecordingPillState) {
        // `.finished` and `.failed` are sent again even if equal, to restart their timers.
        guard newState != pillState || newState.dismissDelay != nil else { return }
        pillState = newState
        onPillStateChanged?(newState)
    }

    private func scheduleReset() {
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, case .finished = self.state else { return }
                self.publish(.idle)
            }
        }
    }

    private func logError(_ context: String, error: Error) {
        #if SAYTYPE_MLX
        if case let Qwen3ASRModelError.missingModelFile(url) = error {
            AppLog.write("\(context): missing model file path=\(url.path)")
            return
        }
        #endif
        AppLog.write("\(context): \(friendly(error))")
    }

    private func friendly(_ error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription {
            description
        } else {
            error.localizedDescription
        }
    }
}
