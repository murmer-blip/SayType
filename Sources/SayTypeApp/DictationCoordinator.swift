import CoreGraphics
import Foundation
import SayTypeCore
#if SAYTYPE_MLX
import SayTypeQwenASR
#endif

@MainActor
final class DictationCoordinator {
    var onWillStartRecording: (() -> Void)?
    var onModeChanged: ((DictationMode) -> Void)?

    private let nativeService: NativeDictationService
    private let bilingualService: (any DictationEngine)?
    private let pasteService: PasteService
    private let requestMicrophoneAccess: @MainActor () async throws -> Void
    private let makeDebugStore: @MainActor () -> DebugSessionStore
    private let isBilingualModelInstalled: () -> Bool
    private let defaults: UserDefaults
    private let stateChanged: (SayTypeState) -> Void

    private var state: SayTypeState = .idle
    private var resetTask: Task<Void, Never>?
    private var pendingCancelTask: Task<Void, Never>?
    private var capsLockEnabledAtRecordingStart = false
    private var sessionEngine: (any DictationEngine)?
    private var pendingModeAfterIdle: DictationMode?
    private var sessionTrace: DictationSessionTrace?
    /// Created by the first captured dictation, so it never exists while capture is off.
    private lazy var debugStore = makeDebugStore()

    private(set) var currentMode: DictationMode

    var isBusy: Bool {
        state.isBusy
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
        stateChanged: @escaping (SayTypeState) -> Void
    ) {
        self.nativeService = nativeService
        self.bilingualService = bilingualService
        self.isBilingualModelInstalled = isBilingualModelInstalled
        self.defaults = defaults
        self.pasteService = pasteService
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.makeDebugStore = makeDebugStore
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
        await pasteService.awaitPendingRestore()
        // `setFailure` can end the busy state while a paste is still in progress.
        return !isBusy && !pasteService.isPasteActive
    }

    func deferTerminationIfPasting(_ reply: @escaping @MainActor () -> Void) -> Bool {
        pasteService.deferTerminationIfNeeded(reply)
    }

    func toggleFromHotKey() {
        AppLog.write("hotkey delivered")
        performToggle(fromHotKey: true)
    }

    func toggle() {
        performToggle(fromHotKey: false)
    }

    func setFailure(_ message: String) {
        publish(.failed(message: message))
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
        onWillStartRecording?()
        capsLockEnabledAtRecordingStart = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        AppLog.write("caps lock at recording start enabled=\(capsLockEnabledAtRecordingStart)")
        Task { await startRecording() }
    }

    private func startRecording() async {
        resetTask?.cancel()
        if let cancelTask = pendingCancelTask {
            publish(.preparing)
            await cancelTask.value
            if pendingCancelTask == cancelTask {
                pendingCancelTask = nil
            }
        }

        if currentMode == .bilingual && !isBilingualModelInstalled() {
            capsLockEnabledAtRecordingStart = false
            AppLog.write("start recording aborted: bilingual model missing on disk")
            applyModeChange(to: .appleFollowKeyboard)
            publish(.failed(message: "Bilingual model files are missing. Download it again from the menu."))
            return
        }

        let engine = activeEngine
        sessionEngine = engine
        let trace = DictationSessionTrace.begin(mode: currentMode, defaults: defaults)
        trace?.capsLock = capsLockEnabledAtRecordingStart
        sessionTrace = trace
        do {
            AppLog.write("start recording requested mode=\(currentMode.rawValue)")
            publish(.preparing)
            if engine.requiresSpeechAuthorization {
                try await PermissionPrompter.requestSpeechAuthorization()
                AppLog.write("speech permission ok")
            }
            try await requestMicrophoneAccess()
            AppLog.write("microphone permission ok")
            try await engine.start(
                trace: trace,
                partial: { [weak self] text in
                    self?.publish(.recording(partialText: text))
                },
                onError: { [weak self] error in
                    self?.handleRuntimeRecordingFailure(error)
                }
            )
            AppLog.write("recording started mode=\(currentMode.rawValue)")
            publish(.recording(partialText: ""))
        } catch {
            sessionEngine = nil
            sessionTrace = nil
            capsLockEnabledAtRecordingStart = false
            logError("start recording failed", error: error)
            await engine.cancel()
            publish(.failed(message: friendly(error)))
            submit(trace, outcome: .startFailed, error: error)
        }
    }

    private func handleRuntimeRecordingFailure(_ error: Error) {
        guard case .recording = state, let engine = sessionEngine else { return }
        let trace = sessionTrace
        sessionEngine = nil
        sessionTrace = nil
        capsLockEnabledAtRecordingStart = false
        logError("recording interrupted", error: error)
        pendingCancelTask = Task { await engine.cancel() }
        publish(.failed(message: friendly(error)))
        submit(trace, outcome: .interrupted, error: error)
    }

    private func stopAndPaste() async {
        guard case .recording = state, let engine = sessionEngine else { return }
        let stopRequestedAt = ContinuousClock.now
        // Taken before the first await, so a later dictation can never be mixed into this one.
        let trace = sessionTrace
        sessionTrace = nil
        var failureOutcome = DebugSessionRecord.Outcome.transcriptionFailed
        let partial = engine.currentText
        do {
            AppLog.write("stop recording requested mode=\(currentMode.rawValue)")
            publish(.transcribing(partialText: partial))
            let transcript = try await engine.stop { [weak self] isLoadingModel in
                guard let self else { return }
                switch self.state {
                case .transcribing, .loadingModel:
                    self.publish(isLoadingModel ? .loadingModel : .transcribing(partialText: partial))
                default:
                    break
                }
            }
            sessionEngine = nil
            let text = TranscriptCapitalization.applyingCapsLock(
                to: transcript,
                enabled: capsLockEnabledAtRecordingStart
            )
            capsLockEnabledAtRecordingStart = false
            AppLog.write("transcription finished chars=\(text.count)")
            guard !text.isEmpty else {
                publish(.finished(text: ""))
                scheduleReset()
                submit(trace, outcome: .empty)
                return
            }
            failureOutcome = .pasteFailed
            publish(.pasting(text: text))
            try await pasteService.copyAndPaste(text)
            let stopToPasteMs = (ContinuousClock.now - stopRequestedAt) / .milliseconds(1)
            AppLog.write("paste posted chars=\(text.count) stopToPasteMs=\(Int(stopToPasteMs))")
            publish(.finished(text: text))
            scheduleReset()
            submit(trace, outcome: .pasted, pastedText: text, stopToPasteMs: stopToPasteMs)
        } catch {
            sessionEngine = nil
            capsLockEnabledAtRecordingStart = false
            logError("stop recording failed", error: error)
            await engine.cancel()
            publish(.failed(message: friendly(error)))
            submit(trace, outcome: failureOutcome, error: error)
        }
    }

    /// Hands a finished dictation to the background writer. Called only after the paste or failure.
    private func submit(
        _ trace: DictationSessionTrace?,
        outcome: DebugSessionRecord.Outcome,
        error: Error? = nil,
        pastedText: String? = nil,
        stopToPasteMs: Double? = nil
    ) {
        guard let trace else { return }
        debugStore.submit(
            trace.makeCapture(
                outcome: outcome,
                failureReason: error.map(friendly),
                pastedText: pastedText,
                stopToPasteMs: stopToPasteMs
            )
        )
    }

    private func publish(_ newState: SayTypeState) {
        state = newState
        stateChanged(newState)
        if !newState.isBusy {
            applyPendingModeIfNeeded()
        }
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
