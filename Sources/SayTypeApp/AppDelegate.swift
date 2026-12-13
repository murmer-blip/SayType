import AppKit
import ApplicationServices
import SayTypeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var hotKeyRegistrar: HotKeyRegistrar?
    private var coordinator: DictationCoordinator?
    private let modelDownloader = Qwen3ModelDownloader()
    #if SAYTYPE_MLX
    private var bilingualService: BilingualDictationService?
    #endif
    private var applePrewarmTask: Task<Void, Never>?
    private var bilingualPrewarmTask: Task<Void, Never>?
    private let walkthroughController = WalkthroughController()
    private var accessibilityTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.write("app launched")
        Qwen3ModelDownloader.sweepStaleStagingDirectories()

        let statusItemController = StatusItemController()
        let modelDownloader = self.modelDownloader

        #if SAYTYPE_MLX
        let bilingualService = BilingualDictationService()
        self.bilingualService = bilingualService
        let coordinator = DictationCoordinator(
            bilingualService: bilingualService,
            isBilingualModelInstalled: { modelDownloader.isModelInstalled },
            stateChanged: { [weak statusItemController] state in
                statusItemController?.render(state)
            }
        )
        #else
        let coordinator = DictationCoordinator(
            isBilingualModelInstalled: { false },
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

        statusItemController.isBilingualModelInstalledProvider = { [weak self] in
            self?.modelDownloader.isModelInstalled ?? false
        }
        statusItemController.setMode(coordinator.currentMode)
        statusItemController.setBilingualModelInstalled(modelDownloader.isModelInstalled)
        statusItemController.setDownloadState(modelDownloader.state)

        statusItemController.onToggle = { [weak coordinator] in
            coordinator?.toggle()
        }
        statusItemController.onSelectMode = { [weak coordinator] mode in
            _ = coordinator?.setMode(mode)
        }
        statusItemController.onStartBilingualDownload = { [weak self] in
            self?.startBilingualDownload()
        }
        statusItemController.onCancelBilingualDownload = { [weak self] in
            self?.modelDownloader.cancelDownload()
        }
        statusItemController.onRemoveBilingualModel = { [weak self] in
            self?.removeBilingualModel()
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

        modelDownloader.onStateChange = { [weak self] downloadState in
            guard let self else { return }
            self.statusItemController?.setDownloadState(downloadState)
            self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            if case let .failed(message) = downloadState {
                self.statusItemController?.showError(
                    title: "Couldn’t download Bilingual speech model",
                    message: message
                )
            }
        }

        self.statusItemController = statusItemController
        self.coordinator = coordinator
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
            startApplePrewarm(for: .appleFollowKeyboard)
        case .bilingual:
            startApplePrewarm(for: .bilingual)
            if modelDownloader.isModelInstalled {
                startBilingualPrewarm()
            }
        }
    }

    private func handleModeChanged(to newMode: DictationMode) {
        statusItemController?.setMode(newMode)
        statusItemController?.setBilingualModelInstalled(modelDownloader.isModelInstalled)

        switch newMode {
        case .appleFollowKeyboard:
            cancelBilingualPrewarm()
            #if SAYTYPE_MLX
            if let service = bilingualService {
                Task { await service.unload(reason: "mode_switch") }
            }
            #endif
            startApplePrewarm(for: .appleFollowKeyboard)
        case .bilingual:
            cancelApplePrewarm()
            if modelDownloader.isModelInstalled {
                startBilingualPrewarm()
            }
        }
    }

    private func startApplePrewarm(for mode: DictationMode) {
        cancelApplePrewarm()
        applePrewarmTask = Task {
            await SpeechAssetPrewarmer.prewarmIfNeeded(for: mode)
        }
    }

    private func cancelApplePrewarm() {
        applePrewarmTask?.cancel()
        applePrewarmTask = nil
    }

    private func startBilingualPrewarm() {
        cancelBilingualPrewarm()
        #if SAYTYPE_MLX
        guard let service = bilingualService else { return }
        bilingualPrewarmTask = Task {
            await service.prewarmInBackground()
        }
        #endif
    }

    private func cancelBilingualPrewarm() {
        bilingualPrewarmTask?.cancel()
        bilingualPrewarmTask = nil
    }

    private func startBilingualDownload() {
        modelDownloader.startDownload { [weak self] in
            guard let self else { return }
            self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            _ = self.coordinator?.setMode(.bilingual)
        }
    }

    private func removeBilingualModel() {
        Task { @MainActor [weak self] in
            guard let self,
                  let coordinator = self.coordinator,
                  !coordinator.isBusy,
                  coordinator.currentMode == .appleFollowKeyboard else {
                return
            }

            self.cancelBilingualPrewarm()
            #if SAYTYPE_MLX
            await self.bilingualService?.unload(reason: "model_removed")
            #endif

            do {
                try self.modelDownloader.removeInstalledModel()
                self.statusItemController?.setBilingualModelInstalled(self.modelDownloader.isModelInstalled)
            } catch {
                self.statusItemController?.showError(
                    title: "Couldn’t remove Bilingual speech model",
                    message: error.localizedDescription
                )
            }
        }
    }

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

    func applicationWillTerminate(_ notification: Notification) {
        cancelApplePrewarm()
        cancelBilingualPrewarm()
        #if SAYTYPE_MLX
        if let service = bilingualService {
            Task { await service.unload(reason: "app_terminate") }
        }
        #endif
        AppLog.write("app terminating")
        accessibilityTimer?.invalidate()
    }
}
