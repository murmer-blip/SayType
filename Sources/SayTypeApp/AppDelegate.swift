import AppKit
import ApplicationServices
import SayTypeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var hotKeyRegistrar: HotKeyRegistrar?
    private var coordinator: DictationCoordinator?
    private var applePrewarmTask: Task<Void, Never>?
    private let walkthroughController = WalkthroughController()
    private var recordingPill: RecordingPillController?
    private var accessibilityTimer: Timer?

    #if SAYTYPE_MLX
    private let modelDownloader = Qwen3ModelDownloader()
    private var bilingualService: BilingualDictationService?
    private var bilingualLifecycleTask: Task<Void, Never>?
    private var isRemovingBilingualModel = false
    private var lastWalkthroughBusyState: Bool?
    private var pendingAlert: (title: String, message: String)?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.write("app launched \(BuildMetadata.current.logDescription)")
        let statusItemController = StatusItemController()

        #if SAYTYPE_MLX
        Qwen3ModelDownloader.sweepStaleStagingDirectories()
        let modelDownloader = self.modelDownloader
        let bilingualService = BilingualDictationService()
        self.bilingualService = bilingualService
        let coordinator = DictationCoordinator(
            bilingualService: bilingualService,
            isBilingualModelInstalled: { modelDownloader.refreshModelInstalled() },
            stateChanged: { [weak self, weak statusItemController] state in
                statusItemController?.render(state)
                if let self,
                   self.walkthroughController.isWindowVisible,
                   self.lastWalkthroughBusyState != state.isBusy {
                    self.syncWalkthroughBilingualState(isBusy: state.isBusy)
                }
                if !state.isBusy { self?.presentPendingAlertIfNeeded() }
            }
        )
        #else
        let coordinator = DictationCoordinator(
            stateChanged: { [weak statusItemController] state in
                statusItemController?.render(state)
            }
        )
        #endif

        coordinator.onWillStartRecording = { [weak self] in
            self?.cancelApplePrewarm()
        }
        coordinator.onModeChanged = { [weak self] newMode in
            self?.handleModeChanged(to: newMode)
        }

        let recordingPill = RecordingPillController()
        self.recordingPill = recordingPill
        coordinator.onPillStateChanged = { [weak recordingPill] state in
            recordingPill?.render(state)
        }
        coordinator.onStatusNoticeChanged = { [weak statusItemController] notice in
            statusItemController?.setStatusNotice(notice)
        }
        statusItemController.setDeliveryMode(coordinator.deliveryMode)
        statusItemController.onSelectDeliveryMode = { [weak coordinator, weak statusItemController] mode in
            guard let coordinator else { return }
            coordinator.setDeliveryMode(mode)
            statusItemController?.setDeliveryMode(coordinator.deliveryMode)
        }

        statusItemController.onToggle = { [weak coordinator] in
            coordinator?.toggle()
        }
        statusItemController.onRequestPermissions = { [weak self] in
            Task { [weak self] in
                _ = await self?.requestPermissions()
            }
        }
        statusItemController.onShowWalkthrough = { [weak self] in
            self?.walkthroughController.show()
        }
        walkthroughController.onRequestPermissions = { [weak self] in
            await self?.requestPermissions() ?? "Please reopen SayType."
        }

        #if SAYTYPE_MLX
        walkthroughController.onSelectMode = { [weak self] mode in
            self?.selectMode(mode)
        }
        walkthroughController.onStartBilingualDownload = { [weak self] in
            self?.startBilingualDownload()
        }
        walkthroughController.onCancelBilingualDownload = { [weak self] in
            self?.cancelBilingualDownload()
        }
        walkthroughController.onRefreshBilingualState = { [weak self] in
            guard let self else { return }
            _ = self.modelDownloader.refreshModelInstalled()
            self.coordinator?.fallbackToAppleIfBilingualModelMissing()
            self.syncWalkthroughBilingualState()
        }
        statusItemController.isBilingualModelInstalledProvider = { [weak self] in
            self?.modelDownloader.refreshModelInstalled() ?? false
        }
        statusItemController.setMode(coordinator.currentMode)
        statusItemController.setBilingualModelInstalled(modelDownloader.isModelInstalled)
        statusItemController.setDownloadState(modelDownloader.state)
        statusItemController.onSelectMode = { [weak self] mode in
            self?.selectMode(mode)
        }
        statusItemController.onStartBilingualDownload = { [weak self] in
            self?.startBilingualDownload()
        }
        statusItemController.onCancelBilingualDownload = { [weak self] in
            self?.cancelBilingualDownload()
        }
        statusItemController.onRemoveBilingualModel = { [weak self] in
            self?.removeBilingualModel()
        }
        statusItemController.onBilingualModelMissing = { [weak self] in
            self?.coordinator?.fallbackToAppleIfBilingualModelMissing()
            self?.syncWalkthroughBilingualState()
        }

        modelDownloader.onStateChange = { [weak self] downloadState in
            guard let self else { return }
            self.statusItemController?.setDownloadState(downloadState)
            self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            if self.walkthroughController.isWindowVisible {
                self.syncWalkthroughBilingualState()
            }
            if case let .failed(message) = downloadState, !self.walkthroughController.isShowingBilingualSetup {
                self.presentOrDeferError(
                    title: "Couldn’t download Bilingual speech model",
                    message: message
                )
            }
        }
        #endif

        self.statusItemController = statusItemController
        self.coordinator = coordinator
        #if SAYTYPE_MLX
        syncWalkthroughBilingualState()
        #endif
        registerHotKeyIfTrusted()

        startStartupPrewarm(for: coordinator.currentMode)

        // Accessibility can be granted while the app is open. No relaunch needed.
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.registerHotKeyIfTrusted() }
        }
        if WalkthroughPreferences.shouldShowOnLaunch() {
            walkthroughController.show()
        }
    }

    private func startStartupPrewarm(for mode: DictationMode) {
        switch mode {
        case .appleFollowKeyboard:
            startApplePrewarm()
        case .bilingual:
            #if SAYTYPE_MLX
            if modelDownloader.isModelInstalled {
                scheduleBilingualLifecycle()
            }
            #endif
        }
    }

    private func handleModeChanged(to newMode: DictationMode) {
        #if SAYTYPE_MLX
        statusItemController?.setMode(newMode)
        statusItemController?.setBilingualModelInstalled(modelDownloader.isModelInstalled)
        syncWalkthroughBilingualState()
        #endif

        switch newMode {
        case .appleFollowKeyboard:
            #if SAYTYPE_MLX
            scheduleBilingualLifecycle()
            #endif
            startApplePrewarm()
        case .bilingual:
            cancelApplePrewarm()
            #if SAYTYPE_MLX
            if modelDownloader.isModelInstalled {
                scheduleBilingualLifecycle()
            }
            #endif
        }
    }

    private func startApplePrewarm() {
        cancelApplePrewarm()
        applePrewarmTask = Task {
            await SpeechAssetPrewarmer.prewarmIfNeeded(for: .appleFollowKeyboard)
        }
    }

    private func cancelApplePrewarm() {
        applePrewarmTask?.cancel()
        applePrewarmTask = nil
    }

    #if SAYTYPE_MLX
    private func scheduleBilingualLifecycle() {
        let previousTask = bilingualLifecycleTask
        previousTask?.cancel()
        bilingualLifecycleTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard !Task.isCancelled,
                  let self,
                  let coordinator = self.coordinator,
                  let service = self.bilingualService else {
                return
            }
            switch coordinator.currentMode {
            case .appleFollowKeyboard:
                await service.unload(reason: "mode_switch")
            case .bilingual:
                guard self.modelDownloader.isModelInstalled else { return }
                await service.prewarmInBackground()
            }
        }
    }

    private func syncWalkthroughBilingualState(isBusy: Bool? = nil) {
        let resolvedBusy = isBusy ?? coordinator?.isBusy ?? false
        lastWalkthroughBusyState = resolvedBusy
        walkthroughController.updateBilingualState(
            WalkthroughController.BilingualState(
                mode: coordinator?.currentMode ?? .appleFollowKeyboard,
                isInstalled: modelDownloader.isModelInstalled,
                downloadState: modelDownloader.state,
                isBusy: resolvedBusy,
                isRemoving: isRemovingBilingualModel
            )
        )
    }

    private func selectMode(_ mode: DictationMode) {
        guard !isRemovingBilingualModel else { return }
        if coordinator?.setMode(mode) == false {
            coordinator?.fallbackToAppleIfBilingualModelMissing()
            statusItemController?.setBilingualModelInstalled(modelDownloader.isModelInstalled)
            syncWalkthroughBilingualState()
        }
    }

    private func cancelBilingualDownload() {
        modelDownloader.cancelDownload()
    }

    private func startBilingualDownload() {
        modelDownloader.startDownload { [weak self] in
            guard let self else { return }
            self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            _ = self.coordinator?.setMode(.bilingual)
            self.syncWalkthroughBilingualState()
        }
    }

    private func removeBilingualModel() {
        guard !isRemovingBilingualModel,
              let coordinator,
              !coordinator.isBusy else {
            return
        }
        isRemovingBilingualModel = true
        statusItemController?.setRemovingBilingualModel(true)
        syncWalkthroughBilingualState()

        if coordinator.currentMode == .bilingual {
            _ = coordinator.setMode(.appleFollowKeyboard)
        }

        let previousTask = bilingualLifecycleTask
        bilingualLifecycleTask = Task { @MainActor [weak self] in
            defer {
                self?.isRemovingBilingualModel = false
                self?.statusItemController?.setRemovingBilingualModel(false)
                self?.syncWalkthroughBilingualState()
            }
            await previousTask?.value
            guard let self,
                  let coordinator = self.coordinator,
                  !coordinator.isBusy,
                  coordinator.currentMode == .appleFollowKeyboard else {
                return
            }

            await self.bilingualService?.unload(reason: "model_removed")
            guard !coordinator.isBusy,
                  coordinator.currentMode == .appleFollowKeyboard else {
                return
            }

            do {
                try self.modelDownloader.removeInstalledModel()
                self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            } catch {
                self.presentOrDeferError(
                    title: "Couldn’t remove Bilingual speech model",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func presentOrDeferError(title: String, message: String) {
        pendingAlert = (title: title, message: message)
        presentPendingAlertIfNeeded()
    }

    private func presentPendingAlertIfNeeded() {
        guard pendingAlert != nil, let coordinator, !coordinator.isBusy else { return }
        // Modal alerts activate SayType. Let the target finish reading the
        // clipboard first, even though a new recording can already begin.
        Task { @MainActor [weak self] in
            guard await coordinator.readyForModalAlert(), let self, let alert = self.pendingAlert else { return }
            self.pendingAlert = nil
            self.statusItemController?.showError(title: alert.title, message: alert.message)
        }
    }
    #endif

    @discardableResult
    private func registerHotKeyIfTrusted() -> String? {
        guard hotKeyRegistrar == nil else { return nil }
        guard AXIsProcessTrusted() else { return "Allow SayType in Accessibility to enable the shortcut." }
        do {
            hotKeyRegistrar = try HotKeyRegistrar(spec: SayTypeDefaults.hotKey) { [weak self] in
                self?.coordinator?.toggleFromHotKey()
            }
            AppLog.write("registered hotkey \(SayTypeDefaults.hotKey.displayName)")
            return nil
        } catch {
            AppLog.write("hotkey registration failed: \(error.localizedDescription)")
            coordinator?.setFailure("Hotkey unavailable: \(error.localizedDescription)")
            return "Hotkey unavailable: \(error.localizedDescription)"
        }
    }

    private func requestPermissions() async -> String {
        do {
            if coordinator?.requiresSpeechAuthorization ?? true {
                try await PermissionPrompter.requestSpeechAuthorization()
            }
            try await PermissionPrompter.requestMicrophoneAccess()
            if !PermissionPrompter.promptForAccessibility() {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                return "Turn on SayType in Accessibility, then return here. No restart needed."
            }
            if let error = registerHotKeyIfTrusted() { return error }
            return "Permissions are ready. You can start dictating."
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
            return "\(description) Allow it in Privacy & Security, then try again."
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Retry after cleanup. A nested terminateLater loop can block pending
        // main-actor key events if Quit is invoked from the main queue.
        let deferred = coordinator?.deferTerminationIfPasting { sender.terminate(nil) }
        return deferred == true ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelApplePrewarm()
        #if SAYTYPE_MLX
        bilingualLifecycleTask?.cancel()
        bilingualLifecycleTask = nil
        #endif
        AppLog.write("app terminating")
        AppLog.flush()
        accessibilityTimer?.invalidate()
    }
}
