import CoreGraphics
import Foundation
import SayTypeCore

@MainActor
final class DictationCoordinator {
    static var isBilingualSupported: Bool {
        #if SAYTYPE_MLX
        true
        #else
        false
        #endif
    }

    var onWillStartRecording: (() -> Void)?
    var onModeChanged: ((DictationMode) -> Void)?

    private let nativeService: NativeDictationService
    #if SAYTYPE_MLX
    private let bilingualService: BilingualDictationService
    #endif
    private let pasteService = PasteService()
    private let isBilingualModelInstalled: () -> Bool
    private let defaults: UserDefaults
    private let stateChanged: (SayTypeState) -> Void

    private var state: SayTypeState = .idle
    private var resetTask: Task<Void, Never>?
    private var capsLockEnabledAtRecordingStart = false
    private var sessionEngine: (any DictationEngine)?
    private var pendingModeAfterIdle: DictationMode?

    private(set) var currentMode: DictationMode

    var isBusy: Bool {
        state.isBusy
    }

    var requiresSpeechAuthorization: Bool {
        activeEngine.requiresSpeechAuthorization
    }

    #if SAYTYPE_MLX
    init(
        nativeService: NativeDictationService = NativeDictationService(),
        bilingualService: BilingualDictationService = BilingualDictationService(),
        isBilingualModelInstalled: @escaping () -> Bool = { Qwen3ModelManifest.isModelInstalled() },
        defaults: UserDefaults = .standard,
        stateChanged: @escaping (SayTypeState) -> Void
    ) {
        self.nativeService = nativeService
        self.bilingualService = bilingualService
        self.isBilingualModelInstalled = isBilingualModelInstalled
        self.defaults = defaults
        self.stateChanged = stateChanged

        let savedMode = DictationModePreferences.current(in: defaults)
        if savedMode == .bilingual && isBilingualModelInstalled() {
            self.currentMode = .bilingual
        } else {
            self.currentMode = .appleFollowKeyboard
            if savedMode != .appleFollowKeyboard {
                DictationModePreferences.set(.appleFollowKeyboard, in: defaults)
                AppLog.write("dictation mode fallback to appleFollowKeyboard (bilingual model unavailable)")
            }
        }

        publish(.idle)
    }
    #else
    init(
        nativeService: NativeDictationService = NativeDictationService(),
        isBilingualModelInstalled: @escaping () -> Bool = { false },
        defaults: UserDefaults = .standard,
        stateChanged: @escaping (SayTypeState) -> Void
    ) {
        self.nativeService = nativeService
        self.isBilingualModelInstalled = isBilingualModelInstalled
        self.defaults = defaults
        self.stateChanged = stateChanged

        let savedMode = DictationModePreferences.current(in: defaults)
        self.currentMode = .appleFollowKeyboard
        if savedMode != .appleFollowKeyboard {
            DictationModePreferences.set(.appleFollowKeyboard, in: defaults)
            AppLog.write("dictation mode fallback to appleFollowKeyboard (MLX unsupported)")
        }

        publish(.idle)
    }
    #endif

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
        #if SAYTYPE_MLX
        switch currentMode {
        case .appleFollowKeyboard:
            nativeService
        case .bilingual:
            bilingualService
        }
        #else
        nativeService
        #endif
    }

    private func canActivate(_ mode: DictationMode) -> Bool {
        switch mode {
        case .appleFollowKeyboard:
            true
        case .bilingual:
            Self.isBilingualSupported && isBilingualModelInstalled()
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
        let engine = activeEngine
        sessionEngine = engine
        do {
            AppLog.write("start recording requested mode=\(currentMode.rawValue)")
            publish(.preparing)
            if engine.requiresSpeechAuthorization {
                try await PermissionPrompter.requestSpeechAuthorization()
                AppLog.write("speech permission ok")
            }
            try await PermissionPrompter.requestMicrophoneAccess()
            AppLog.write("microphone permission ok")
            try await engine.start { [weak self] text in
                self?.publish(.recording(partialText: text))
            }
            AppLog.write("recording started mode=\(currentMode.rawValue)")
            publish(.recording(partialText: ""))
        } catch {
            sessionEngine = nil
            capsLockEnabledAtRecordingStart = false
            AppLog.write("start recording failed: \(friendly(error))")
            await engine.cancel()
            publish(.failed(message: friendly(error)))
        }
    }

    private func stopAndPaste() async {
        let engine = sessionEngine ?? activeEngine
        let partial = engine.currentText
        do {
            AppLog.write("stop recording requested mode=\(currentMode.rawValue)")
            publish(.transcribing(partialText: partial))
            let transcript = try await engine.stop { [weak self] status in
                guard let self, case .transcribing = self.state else { return }
                self.publish(.transcribing(partialText: status))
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
                return
            }
            publish(.pasting(text: text))
            try await pasteService.copyAndPaste(text)
            AppLog.write("paste posted chars=\(text.count)")
            publish(.finished(text: text))
            scheduleReset()
        } catch {
            sessionEngine = nil
            capsLockEnabledAtRecordingStart = false
            AppLog.write("stop recording failed: \(friendly(error))")
            await engine.cancel()
            publish(.failed(message: friendly(error)))
        }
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

    private func friendly(_ error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription {
            description
        } else {
            error.localizedDescription
        }
    }
}
