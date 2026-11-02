import AppKit
import ApplicationServices
import SayTypeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var hotKeyRegistrar: HotKeyRegistrar?
    private var coordinator: DictationCoordinator?
    private var assetPrewarmTask: Task<Void, Never>?
    private let walkthroughController = WalkthroughController()
    private var accessibilityTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.write("app launched")
        let statusItemController = StatusItemController()
        let coordinator = DictationCoordinator(
            stateChanged: { [weak statusItemController] state in
                statusItemController?.render(state)
            }
        )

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

        self.statusItemController = statusItemController
        self.coordinator = coordinator
        registerHotKeyIfTrusted()

        assetPrewarmTask = Task {
            await SpeechAssetPrewarmer.prewarmDefaultLocales()
        }

        // Accessibility can be granted while the app is open. No relaunch needed.
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.registerHotKeyIfTrusted() }
        }
        if WalkthroughPreferences.shouldShowOnLaunch() {
            walkthroughController.show()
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
            try await PermissionPrompter.requestSpeechAuthorization()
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
        assetPrewarmTask?.cancel()
        AppLog.write("app terminating")
        accessibilityTimer?.invalidate()
    }
}
